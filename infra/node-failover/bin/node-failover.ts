#!/usr/bin/env node
import { App, Tags } from "aws-cdk-lib";
import { NodeFailoverStack } from "../lib/node-failover-stack";

const app = new App();
const c = (key: string, fallback?: string): string => {
  const v = app.node.tryGetContext(key);
  if (v !== undefined && v !== null && v !== "") return String(v);
  if (fallback === undefined) throw new Error(`missing context value: ${key} (pass -c ${key}=...)`);
  return fallback;
};
const whole = (key: string, fallback: string, min: number, max: number): number => {
  const v = Number(c(key, fallback));
  if (!Number.isInteger(v) || v < min || v > max) throw new Error(`${key} must be a whole number from ${min} to ${max}`);
  return v;
};
const envName = c("envName");
Tags.of(app).add("ManagedBy", "strato-platform/infra");

new NodeFailoverStack(app, `node-failover-${envName}`, {
  env: { account: process.env.CDK_DEFAULT_ACCOUNT, region: process.env.CDK_DEFAULT_REGION },
  envName,
  listenerArn: c("listenerArn"),
  topicArn: c("topicArn"),
  // A round of probes can take 3 seconds and a run lasts a minute: a shorter interval would make
  // the run outlast its timeout, a longer one would leave it nothing to probe.
  probeSeconds: whole("probeSeconds", "5", 3, 60),
  failProbes: whole("failProbes", "3", 1, 60),
  repeatSeconds: whole("repeatSeconds", "900", 60, 86400),
});
