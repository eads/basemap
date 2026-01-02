import path from "path";
import { StackContext } from "sst/constructs";
import * as cdk from "aws-cdk-lib";
import * as acm from "aws-cdk-lib/aws-certificatemanager";
import * as cloudfront from "aws-cdk-lib/aws-cloudfront";
import * as origins from "aws-cdk-lib/aws-cloudfront-origins";
import * as ec2 from "aws-cdk-lib/aws-ec2";
import * as ecs from "aws-cdk-lib/aws-ecs";
import * as events from "aws-cdk-lib/aws-events";
import * as targets from "aws-cdk-lib/aws-events-targets";
import * as iam from "aws-cdk-lib/aws-iam";
import * as logs from "aws-cdk-lib/aws-logs";
import * as route53 from "aws-cdk-lib/aws-route53";
import * as route53Targets from "aws-cdk-lib/aws-route53-targets";
import * as s3 from "aws-cdk-lib/aws-s3";

const DEFAULT_CORS_ALLOW_LIST = [
  "http://localhost:*",
  "https://*.groupvisual.org",
  "https://*.recoveredfactory.net"
];

function parseCorsAllowList(raw: string | undefined): string[] {
  if (!raw) {
    return DEFAULT_CORS_ALLOW_LIST;
  }
  return raw
    .split(",")
    .map((item) => item.trim())
    .filter(Boolean);
}

function buildCorsMatcherCode(patterns: string[]): string {
  const patternJson = JSON.stringify(patterns);
  return `
var patterns = ${patternJson};

function matchPattern(pattern, value) {
  if (pattern === "*") {
    return true;
  }
  var parts = pattern.split("*");
  if (parts.length === 1) {
    return pattern === value;
  }
  var pos = 0;
  for (var i = 0; i < parts.length; i++) {
    var part = parts[i];
    if (part === "") {
      continue;
    }
    var idx = value.indexOf(part, pos);
    if (idx === -1) {
      return false;
    }
    if (i === 0 && pattern[0] !== "*" && idx !== 0) {
      return false;
    }
    pos = idx + part.length;
  }
  if (pattern[pattern.length - 1] !== "*" && pos !== value.length) {
    return false;
  }
  return true;
}

function isAllowedOrigin(origin) {
  for (var i = 0; i < patterns.length; i++) {
    if (matchPattern(patterns[i], origin)) {
      return true;
    }
  }
  return false;
}
`;
}

function buildCorsRequestFunction(patterns: string[]): string {
  return (
    buildCorsMatcherCode(patterns) +
    `
function handler(event) {
  var request = event.request;
  var originHeader = request.headers.origin;
  var origin = originHeader ? originHeader.value : "";
  var allowed = origin && isAllowedOrigin(origin);

  if (request.method === "OPTIONS") {
    if (!allowed) {
      return {
        statusCode: 403,
        statusDescription: "Forbidden"
      };
    }
    return {
      statusCode: 204,
      statusDescription: "No Content",
      headers: {
        "access-control-allow-origin": { value: origin },
        "access-control-allow-methods": { value: "GET,HEAD,OPTIONS" },
        "access-control-allow-headers": { value: "Origin,Content-Type,Accept,Range" },
        "access-control-max-age": { value: "86400" },
        "vary": { value: "Origin" }
      }
    };
  }

  return request;
}
`
  );
}

function buildCorsResponseFunction(patterns: string[]): string {
  return (
    buildCorsMatcherCode(patterns) +
    `
function handler(event) {
  var response = event.response;
  var request = event.request;
  var originHeader = request.headers.origin;
  var origin = originHeader ? originHeader.value : "";

  if (origin && isAllowedOrigin(origin)) {
    response.headers["access-control-allow-origin"] = { value: origin };
    response.headers["access-control-allow-methods"] = { value: "GET,HEAD,OPTIONS" };
    response.headers["access-control-allow-headers"] = { value: "Origin,Content-Type,Accept,Range" };
    response.headers["access-control-expose-headers"] = {
      value: "Accept-Ranges,Content-Length,Content-Range"
    };
    response.headers["vary"] = { value: "Origin" };
  }

  return response;
}
`
  );
}

export function BasemapStack({ stack }: StackContext) {
  const domainName = process.env.DOMAIN_NAME ?? "pmtiles.grupovisual.org";
  const hostedZoneName = process.env.HOSTED_ZONE_NAME ?? "grupovisual.org";
  const corsAllowList = parseCorsAllowList(process.env.CORS_ALLOW_ORIGINS);

  const bucket = new s3.Bucket(stack, "PmtilesBucket", {
    blockPublicAccess: s3.BlockPublicAccess.BLOCK_ALL,
    encryption: s3.BucketEncryption.S3_MANAGED,
    enforceSSL: true,
    removalPolicy: cdk.RemovalPolicy.RETAIN
  });

  const originAccessIdentity = new cloudfront.OriginAccessIdentity(stack, "Oai");
  bucket.addToResourcePolicy(
    new iam.PolicyStatement({
      actions: ["s3:GetObject"],
      resources: [bucket.arnForObjects("*")],
      principals: [
        new iam.CanonicalUserPrincipal(
          originAccessIdentity.cloudFrontOriginAccessIdentityS3CanonicalUserId
        )
      ]
    })
  );

  const corsRequestFunction = new cloudfront.Function(stack, "CorsRequestFunction", {
    code: cloudfront.FunctionCode.fromInline(
      buildCorsRequestFunction(corsAllowList)
    )
  });

  const corsResponseFunction = new cloudfront.Function(stack, "CorsResponseFunction", {
    code: cloudfront.FunctionCode.fromInline(
      buildCorsResponseFunction(corsAllowList)
    )
  });

  const hostedZone = route53.HostedZone.fromLookup(stack, "HostedZone", {
    domainName: hostedZoneName
  });

  const certificate = new acm.DnsValidatedCertificate(stack, "Certificate", {
    domainName,
    hostedZone,
    region: "us-east-1"
  });

  const distribution = new cloudfront.Distribution(stack, "Distribution", {
    defaultBehavior: {
      origin: new origins.S3Origin(bucket, { originAccessIdentity }),
      viewerProtocolPolicy: cloudfront.ViewerProtocolPolicy.REDIRECT_TO_HTTPS,
      allowedMethods: cloudfront.AllowedMethods.ALLOW_GET_HEAD_OPTIONS,
      cachePolicy: cloudfront.CachePolicy.CACHING_OPTIMIZED,
      functionAssociations: [
        {
          function: corsRequestFunction,
          eventType: cloudfront.FunctionEventType.VIEWER_REQUEST
        },
        {
          function: corsResponseFunction,
          eventType: cloudfront.FunctionEventType.VIEWER_RESPONSE
        }
      ]
    },
    domainNames: [domainName],
    certificate
  });

  new route53.ARecord(stack, "AliasRecord", {
    zone: hostedZone,
    recordName: domainName,
    target: route53.RecordTarget.fromAlias(
      new route53Targets.CloudFrontTarget(distribution)
    )
  });

  const vpc = new ec2.Vpc(stack, "SyncVpc", {
    maxAzs: 2,
    natGateways: 0,
    subnetConfiguration: [
      {
        name: "public",
        subnetType: ec2.SubnetType.PUBLIC
      }
    ]
  });

  const cluster = new ecs.Cluster(stack, "SyncCluster", { vpc });

  const taskDefinition = new ecs.FargateTaskDefinition(stack, "SyncTask", {
    cpu: 1024,
    memoryLimitMiB: 4096,
    ephemeralStorageGiB: 200
  });

  const logGroup = new logs.LogGroup(stack, "SyncLogs", {
    retention: logs.RetentionDays.ONE_MONTH
  });

  taskDefinition.addContainer("SyncContainer", {
    image: ecs.ContainerImage.fromAsset(path.join(__dirname, "..", "sync")),
    logging: ecs.LogDrivers.awsLogs({
      logGroup,
      streamPrefix: "sync"
    }),
    environment: {
      BUCKET_NAME: bucket.bucketName,
      CLOUDFRONT_DISTRIBUTION_ID: distribution.distributionId,
      OBJECT_KEY: "latest.pmtiles",
      MANIFEST_KEY: "manifest.json",
      SOURCE_INDEX_URL: "https://maps.protomaps.com/builds/"
    }
  });

  bucket.grantReadWrite(taskDefinition.taskRole);

  taskDefinition.taskRole.addToPrincipalPolicy(
    new iam.PolicyStatement({
      actions: ["cloudfront:CreateInvalidation"],
      resources: [
        `arn:${cdk.Aws.PARTITION}:cloudfront::${cdk.Aws.ACCOUNT_ID}:distribution/${distribution.distributionId}`
      ]
    })
  );

  const taskSecurityGroup = new ec2.SecurityGroup(stack, "SyncSecurityGroup", {
    vpc,
    allowAllOutbound: true
  });

  const scheduleRule = new events.Rule(stack, "DailySyncRule", {
    schedule: events.Schedule.rate(cdk.Duration.days(1))
  });

  scheduleRule.addTarget(
    new targets.EcsTask({
      cluster,
      taskDefinition,
      securityGroups: [taskSecurityGroup],
      subnetSelection: { subnetType: ec2.SubnetType.PUBLIC },
      assignPublicIp: true
    })
  );

  stack.addOutputs({
    BucketName: bucket.bucketName,
    DistributionId: distribution.distributionId,
    DistributionDomain: distribution.domainName,
    PmtilesUrl: `https://${domainName}/latest.pmtiles`,
    ManifestUrl: `https://${domainName}/manifest.json`
  });
}
