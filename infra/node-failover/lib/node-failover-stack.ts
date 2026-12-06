import * as path from "path";
import { Duration, RemovalPolicy, Stack, StackProps } from "aws-cdk-lib";
import * as cloudwatch from "aws-cdk-lib/aws-cloudwatch";
import * as cloudwatchActions from "aws-cdk-lib/aws-cloudwatch-actions";
import * as events from "aws-cdk-lib/aws-events";
import * as targets from "aws-cdk-lib/aws-events-targets";
import * as iam from "aws-cdk-lib/aws-iam";
import * as lambda from "aws-cdk-lib/aws-lambda";
import * as logs from "aws-cdk-lib/aws-logs";
import * as sns from "aws-cdk-lib/aws-sns";
import * as ssm from "aws-cdk-lib/aws-ssm";
import { Construct } from "constructs";

export interface NodeFailoverStackProps extends StackProps {
  envName: string;
  /** The listener whose default action forwards to one target group per node. */
  listenerArn: string;
  /** The topic every alert goes to. */
  topicArn: string;
  probeSeconds: number;
  failProbes: number;
  repeatSeconds: number;
}

export class NodeFailoverStack extends Stack {
  constructor(scope: Construct, id: string, props: NodeFailoverStackProps) {
    super(scope, id, props);
    const name = `node-failover-${props.envName}`;
    const topic = sns.Topic.fromTopicArn(this, "Topic", props.topicArn);

    const state = new ssm.StringParameter(this, "State", {
      parameterName: `/node-failover/${props.envName}/state`,
      stringValue: "{}",
    });

    const fn = new lambda.Function(this, "Function", {
      functionName: name,
      runtime: lambda.Runtime.PYTHON_3_13,
      handler: "handler.handler",
      code: lambda.Code.fromAsset(path.join(__dirname, "../lambda")),
      // A run probes for most of its minute.
      timeout: Duration.seconds(70),
      // One run at a time: a run that outlasts its minute must not write the state or the listener
      // together with the next one.
      reservedConcurrentExecutions: 1,
      // A run that failed, or that had to wait a minute for the one before it, is dropped: the
      // next minute's run takes over.
      retryAttempts: 0,
      maxEventAge: Duration.minutes(1),
      logGroup: new logs.LogGroup(this, "Logs", {
        logGroupName: `/aws/lambda/${name}`,
        retention: logs.RetentionDays.ONE_MONTH,
        removalPolicy: RemovalPolicy.DESTROY,
      }),
      environment: {
        ENV_NAME: props.envName,
        LISTENER_ARN: props.listenerArn,
        TOPIC_ARN: props.topicArn,
        STATE_PARAM: state.parameterName,
        PROBE_SECONDS: String(props.probeSeconds),
        FAIL_PROBES: String(props.failProbes),
        REPEAT_SECONDS: String(props.repeatSeconds),
      },
    });
    state.grantRead(fn);
    state.grantWrite(fn);
    topic.grantPublish(fn);
    fn.addToRolePolicy(new iam.PolicyStatement({
      actions: ["elasticloadbalancing:DescribeListeners", "elasticloadbalancing:DescribeTargetGroups", "elasticloadbalancing:DescribeTargetHealth", "ec2:DescribeInstances"],
      resources: ["*"],
    }));
    fn.addToRolePolicy(new iam.PolicyStatement({
      actions: ["elasticloadbalancing:ModifyListener"],
      resources: [props.listenerArn],
    }));

    new events.Rule(this, "EveryMinute", {
      ruleName: name,
      schedule: events.Schedule.rate(Duration.minutes(1)),
      targets: [new targets.LambdaFunction(fn)],
    });

    // The switcher itself failing would otherwise go unseen.
    new cloudwatch.Alarm(this, "Failing", {
      alarmName: `${name}-failing`,
      alarmDescription: `The ${name} function has failed for five minutes in a row: nothing is watching the active node.`,
      metric: fn.metricErrors({ period: Duration.minutes(1), statistic: "Sum" }),
      threshold: 1,
      comparisonOperator: cloudwatch.ComparisonOperator.GREATER_THAN_OR_EQUAL_TO_THRESHOLD,
      evaluationPeriods: 5,
      treatMissingData: cloudwatch.TreatMissingData.NOT_BREACHING,
    }).addAlarmAction(new cloudwatchActions.SnsAction(topic));

    // A function that does not run records no error: a schedule that is off, or a function that
    // is throttled, would otherwise go unseen too. It reports OK as well: it is in alarm until the
    // first run after a deploy and while the schedule is disabled on purpose.
    const notRunning = new cloudwatch.Alarm(this, "NotRunning", {
      alarmName: `${name}-not-running`,
      alarmDescription: `The ${name} function has not run for five minutes: nothing is watching the active node.`,
      metric: fn.metricInvocations({ period: Duration.minutes(1), statistic: "Sum" }),
      threshold: 1,
      comparisonOperator: cloudwatch.ComparisonOperator.LESS_THAN_THRESHOLD,
      evaluationPeriods: 5,
      treatMissingData: cloudwatch.TreatMissingData.BREACHING,
    });
    notRunning.addAlarmAction(new cloudwatchActions.SnsAction(topic));
    notRunning.addOkAction(new cloudwatchActions.SnsAction(topic));
  }
}
