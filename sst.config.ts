import type { SSTConfig } from "sst";
import { BasemapStack } from "./stacks/BasemapStack";

export default {
  config(_input) {
    return {
      name: "basemap",
      region: process.env.AWS_REGION ?? "us-east-1"
    };
  },
  stacks(app) {
    app.stack(BasemapStack);
  }
} satisfies SSTConfig;
