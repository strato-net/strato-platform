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
// A probe can take 3 seconds: at a shorter interval the run outlasts its timeout, and at 3 a node
// whose probe is just ending misses the next one. A run lasts a minute: an interval that does not
// divide it skips the probes before the next run.
const probeSeconds = whole("probeSeconds", "5", 4, 60);
if (60 % probeSeconds) throw new Error("probeSeconds must divide 60: 4, 5, 6, 10, 12, 15, 20, 30 or 60");
Tags.of(app).add("ManagedBy", "strato-platform/infra");

new NodeFailoverStack(app, `node-failover-${envName}`, {
  env: { account: process.env.CDK_DEFAULT_ACCOUNT, region: process.env.CDK_DEFAULT_REGION },
  envName,
  listenerArn: c("listenerArn"),
  topicArn: c("topicArn"),
  probeSeconds,
  failProbes: whole("failProbes", "3", 1, 60),
  repeatSeconds: whole("repeatSeconds", "900", 60, 86400),
});
