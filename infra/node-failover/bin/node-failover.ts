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
const envName = c("envName");
Tags.of(app).add("ManagedBy", "strato-platform/infra");

new NodeFailoverStack(app, `node-failover-${envName}`, {
  env: { account: process.env.CDK_DEFAULT_ACCOUNT, region: process.env.CDK_DEFAULT_REGION },
  envName,
  listenerArn: c("listenerArn"),
  topicArn: c("topicArn"),
  probeSeconds: Number(c("probeSeconds", "5")),
  failProbes: Number(c("failProbes", "3")),
  repeatSeconds: Number(c("repeatSeconds", "900")),
});
