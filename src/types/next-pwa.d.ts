declare module "next-pwa" {
  import type { NextConfig } from "next";

  interface PWAOptions {
    dest: string;
    disable?: boolean;
    register?: boolean;
    skipWaiting?: boolean;
    buildExcludes?: string[];
    [key: string]: any; // allow extra options
  }

  // The actual function exported by next-pwa
  export default function withPWA(
    options: PWAOptions
  ): (nextConfig: NextConfig) => NextConfig;
}
