import type { NextConfig } from "next";
import withPWA from "next-pwa";

const withPWACfg = withPWA({
  dest: "public",
  register: true,
  skipWaiting: true,
  disable: process.env.NODE_ENV === "development", // optional: off in dev
});

const nextConfig: NextConfig = {
  reactStrictMode: true,
  swcMinify: true,
  // i18n, redirects, headers, etc. can live here
};

export default withPWACfg(nextConfig);
