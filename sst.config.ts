/// <reference path="./.sst/platform/config.d.ts" />

const DEFAULT_CORS_ALLOW_LIST = [
  "http://localhost:*",
  "https://vsr.recoveredfactory.net",
  "https://staging.vsr.recoveredfactory.net",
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

export default $config({
  app() {
    return {
      name: "basemap",
      home: "aws",
      region: process.env.AWS_REGION ?? "us-east-1"
    };
  },
  async run() {
    const domainName = process.env.DOMAIN_NAME ?? "pmtiles.grupovisual.org";
    const hostedZoneName = process.env.HOSTED_ZONE_NAME ?? "grupovisual.org";
    const corsAllowList = parseCorsAllowList(process.env.CORS_ALLOW_ORIGINS);
    const sourceIndexUrl =
      process.env.SOURCE_INDEX_URL ??
      "https://build-metadata.protomaps.dev/builds.json";
    const objectKey = process.env.OBJECT_KEY ?? "latest.pmtiles";
    const manifestKey = process.env.MANIFEST_KEY ?? "manifest.json";
    const forceImageRebuild = process.env.SYNC_IMAGE_NO_CACHE === "1";

    const hostedZone = aws.route53.getZoneOutput({
      name: hostedZoneName,
      privateZone: false
    });

    const originAccessIdentity = new aws.cloudfront.OriginAccessIdentity(
      "PmtilesOai",
      {
        comment: "OAI for pmtiles bucket"
      }
    );

    const bucket = new sst.aws.Bucket("PmtilesBucket", {
      enforceHttps: true,
      transform: {
        bucket: {
          forceDestroy: false
        }
      },
      policy: [
        {
          actions: ["s3:GetObject"],
          principals: [
            {
              type: "aws",
              identifiers: [originAccessIdentity.iamArn]
            }
          ],
          paths: ["*"]
        }
      ]
    });

    const corsRequestFunction = new aws.cloudfront.Function(
      "CorsRequestFunction",
      {
        runtime: "cloudfront-js-1.0",
        comment: "CORS preflight handler",
        code: buildCorsRequestFunction(corsAllowList)
      }
    );

    const corsResponseFunction = new aws.cloudfront.Function(
      "CorsResponseFunction",
      {
        runtime: "cloudfront-js-1.0",
        comment: "CORS response handler",
        code: buildCorsResponseFunction(corsAllowList)
      }
    );

    const cachePolicy = aws.cloudfront.getCachePolicyOutput({
      name: "Managed-CachingOptimized"
    });

    const cdn = new sst.aws.Cdn("PmtilesCdn", {
      domain: {
        name: domainName,
        dns: sst.aws.dns({ zone: hostedZone.zoneId })
      },
      origins: [
        {
          originId: "pmtiles",
          domainName: bucket.domain,
          s3OriginConfig: {
            originAccessIdentity: originAccessIdentity.cloudfrontAccessIdentityPath
          }
        }
      ],
      defaultCacheBehavior: {
        targetOriginId: "pmtiles",
        viewerProtocolPolicy: "redirect-to-https",
        allowedMethods: ["GET", "HEAD", "OPTIONS"],
        cachedMethods: ["GET", "HEAD", "OPTIONS"],
        cachePolicyId: cachePolicy.id,
        compress: true,
        functionAssociations: [
          {
            eventType: "viewer-request",
            functionArn: corsRequestFunction.arn
          },
          {
            eventType: "viewer-response",
            functionArn: corsResponseFunction.arn
          }
        ]
      }
    });

    const vpc = new sst.aws.Vpc("SyncVpc");
    const cluster = new sst.aws.Cluster("SyncCluster", { vpc });

    const taskEnv = {
      BUCKET_NAME: bucket.name,
      CLOUDFRONT_DISTRIBUTION_ID: cdn.nodes.distribution.id,
      OBJECT_KEY: objectKey,
      MANIFEST_KEY: manifestKey,
      SOURCE_INDEX_URL: sourceIndexUrl,
      ...(process.env.SOURCE_BASE_URL
        ? { SOURCE_BASE_URL: process.env.SOURCE_BASE_URL }
        : {}),
      ...(process.env.SOURCE_FILE_REGEX
        ? { SOURCE_FILE_REGEX: process.env.SOURCE_FILE_REGEX }
        : {})
    };

    const task = new sst.aws.Task("SyncTask", {
      cluster,
      cpu: "1 vCPU",
      memory: "4 GB",
      storage: "200 GB",
      image: {
        context: "./sync",
        dockerfile: "Dockerfile"
      },
      transform: forceImageRebuild
        ? {
            image: {
              noCache: true,
              pull: true
            }
          }
        : undefined,
      environment: taskEnv,
      publicIp: true,
      link: [bucket],
      permissions: [
        sst.aws.permission({
          actions: ["cloudfront:CreateInvalidation"],
          resources: [cdn.nodes.distribution.arn]
        })
      ]
    });

    new sst.aws.Cron("DailySync", {
      schedule: "rate(1 day)",
      task
    });

    return {
      bucketName: bucket.name,
      distributionId: cdn.nodes.distribution.id,
      distributionDomain: cdn.nodes.distribution.domainName,
      syncClusterArn: cluster.nodes.cluster.arn,
      syncClusterName: cluster.nodes.cluster.name,
      syncTaskDefinitionArn: task.nodes.taskDefinition.arn,
      syncSubnets: vpc.publicSubnets,
      syncSecurityGroups: vpc.securityGroups,
      pmtilesUrl: `https://${domainName}/${objectKey}`,
      manifestUrl: `https://${domainName}/${manifestKey}`
    };
  }
});
