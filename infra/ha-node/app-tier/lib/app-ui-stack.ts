import { CfnOutput, Duration, RemovalPolicy, Stack, StackProps } from "aws-cdk-lib";
import * as acm from "aws-cdk-lib/aws-certificatemanager";
import * as cloudfront from "aws-cdk-lib/aws-cloudfront";
import * as origins from "aws-cdk-lib/aws-cloudfront-origins";
import * as elbv2 from "aws-cdk-lib/aws-elasticloadbalancingv2";
import * as s3 from "aws-cdk-lib/aws-s3";
import * as s3deploy from "aws-cdk-lib/aws-s3-deployment";
import { Construct } from "constructs";
import * as fs from "node:fs";
import * as path from "node:path";
import { AppTierConfig } from "./config";
import { deploymentPrefix } from "./naming";

export interface AppUiStackProps extends StackProps {
  config: AppTierConfig;
  loadBalancer: elbv2.IApplicationLoadBalancer;
  albUsesHttps: boolean;
  /** The us-east-1 certificate for `config.domainName` (from CertificateStack); `config.cloudfrontCertificateArn` otherwise. */
  certificate?: acm.ICertificate;
}

/** Paths CloudFront sends to the app tier's nginx rather than the bucket. */
const API_PATHS = ["/api/*", "/api-docs*", "/auth/*", "/login", "/rpc", "/_ping"];

/**
 * Viewer-request function for the bucket: client-side routes (no file
 * extension in the last segment) get index.html. A function rather than the
 * distribution's error responses, which apply to every behavior and would
 * turn the app tier's own 403s and 404s into the page with a 200.
 */
const UI_ROUTES = `
function handler(event) {
  var request = event.request;
  var uri = request.uri;
  if (uri.slice(uri.lastIndexOf("/") + 1).indexOf(".") === -1) {
    request.uri = "/index.html";
  }
  return request;
}
`;

/**
 * The app UI: the built Vite bundle in a private bucket behind CloudFront,
 * with the API, auth and RPC paths routed to the app tier's load balancer so
 * the browser sees one origin, exactly as it did behind the node's nginx.
 */
export class AppUiStack extends Stack {
  constructor(scope: Construct, id: string, props: AppUiStackProps) {
    super(scope, id, props);
    const { config } = props;

    const bucket = new s3.Bucket(this, "UiBucket", {
      blockPublicAccess: s3.BlockPublicAccess.BLOCK_ALL,
      encryption: s3.BucketEncryption.S3_MANAGED,
      enforceSSL: true,
      removalPolicy: RemovalPolicy.RETAIN,
    });

    const albOrigin = new origins.LoadBalancerV2Origin(props.loadBalancer, {
      protocolPolicy: props.albUsesHttps ? cloudfront.OriginProtocolPolicy.HTTPS_ONLY : cloudfront.OriginProtocolPolicy.HTTP_ONLY,
      readTimeout: Duration.seconds(60),
    });
    const apiBehavior: cloudfront.BehaviorOptions = {
      origin: albOrigin,
      allowedMethods: cloudfront.AllowedMethods.ALLOW_ALL,
      cachePolicy: cloudfront.CachePolicy.CACHING_DISABLED,
      // Cookies, auth headers and query strings all reach nginx unchanged.
      originRequestPolicy: cloudfront.OriginRequestPolicy.ALL_VIEWER,
      viewerProtocolPolicy: cloudfront.ViewerProtocolPolicy.REDIRECT_TO_HTTPS,
    };

    // Chart series from the history service are anonymous and carry their own
    // Cache-Control per resolution, so CloudFront caches them by URL and query.
    const historyBehavior: cloudfront.BehaviorOptions = {
      origin: albOrigin,
      allowedMethods: cloudfront.AllowedMethods.ALLOW_GET_HEAD_OPTIONS,
      cachePolicy: cloudfront.CachePolicy.USE_ORIGIN_CACHE_CONTROL_HEADERS_QUERY_STRINGS,
      // With the viewer's Host, as the behavior above: over https CloudFront
      // checks the ALB's certificate against the Host it sends, and the
      // certificate is the app hostname's, not the ALB's own name.
      originRequestPolicy: cloudfront.OriginRequestPolicy.ALL_VIEWER,
      viewerProtocolPolicy: cloudfront.ViewerProtocolPolicy.REDIRECT_TO_HTTPS,
    };

    const routes = new cloudfront.Function(this, "UiRoutes", {
      functionName: `${deploymentPrefix(config.envName)}-app-UiRoutes`,
      runtime: cloudfront.FunctionRuntime.JS_2_0,
      comment: `${deploymentPrefix(config.envName)} app: client-side routes`,
      code: cloudfront.FunctionCode.fromInline(UI_ROUTES),
    });

    const certificate =
      props.certificate ?? (config.cloudfrontCertificateArn ? acm.Certificate.fromCertificateArn(this, "CfCert", config.cloudfrontCertificateArn) : undefined);
    const distribution = new cloudfront.Distribution(this, "Distribution", {
      comment: `${deploymentPrefix(config.envName)} app`,
      defaultRootObject: "index.html",
      defaultBehavior: {
        origin: origins.S3BucketOrigin.withOriginAccessControl(bucket, { originAccessControl: new cloudfront.S3OriginAccessControl(this, "Oac", { originAccessControlName: `${deploymentPrefix(config.envName)}-app-ui` }) }),
        viewerProtocolPolicy: cloudfront.ViewerProtocolPolicy.REDIRECT_TO_HTTPS,
        cachePolicy: cloudfront.CachePolicy.CACHING_OPTIMIZED,
        functionAssociations: [{ function: routes, eventType: cloudfront.FunctionEventType.VIEWER_REQUEST }],
      },
      additionalBehaviors: {
        ...Object.fromEntries(API_PATHS.map((p) => [p, apiBehavior])),
        ...(config.history ? { "/history-api/*": historyBehavior } : {}),
      },
      ...(config.domainName && certificate
        ? {
            domainNames: [config.domainName],
            certificate,
            minimumProtocolVersion: cloudfront.SecurityPolicyProtocol.TLS_V1_2_2021,
          }
        : {}),
    });

    // The bundle is built outside CDK (`npm run build` in app/ui); config.js is
    // rendered here from context, matching app/ui/render-config.sh.
    const dist = path.resolve(process.env.STRATO_PLATFORM_DIR ?? path.resolve(__dirname, "../../../.."), "app/ui/dist");
    if (config.deployUi) {
      if (!fs.existsSync(path.join(dist, "index.html"))) {
        throw new Error(`deployUi is set but ${dist} has no build; run "npm run build" in app/ui first`);
      }
      const configJs = [
        "window.ENV = {",
        `  CHAIN_ID: ${config.chainId},`,
        `  NETWORK_NAME: "${config.networkName}",`,
        `  POSTHOG_KEY: "${config.backendEnvironment.POSTHOG_KEY ?? ""}",`,
        `  POSTHOG_HOST: "${config.backendEnvironment.POSTHOG_HOST ?? ""}",`,
        `  GOOGLE_ANALYTICS_ID: "${config.backendEnvironment.GOOGLE_ANALYTICS_ID ?? ""}"`,
        "};",
        "",
      ].join("\n");
      new s3deploy.BucketDeployment(this, "UiDeployment", {
        destinationBucket: bucket,
        sources: [s3deploy.Source.asset(dist, { exclude: ["config.js"] }), s3deploy.Source.data("config.js", configJs)],
        distribution,
        distributionPaths: ["/*"],
        prune: true,
      });
    }

    new CfnOutput(this, "DistributionDomainName", { value: distribution.distributionDomainName });
    if (config.domainName) {
      new CfnOutput(this, "HostnameRecord", {
        value: `${config.domainName} CNAME ${distribution.distributionDomainName}`,
        description: "The record to create at the registrar for the app's hostname",
      });
    }
    new CfnOutput(this, "UiBucketName", { value: bucket.bucketName });
  }
}
