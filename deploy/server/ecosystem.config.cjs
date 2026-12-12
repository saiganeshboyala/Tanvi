// PM2 process file for the Tanvi web app on a single EC2 instance.
// Start (as the `tanvi` user):  pm2 start /srv/tanvi/app/deploy/server/ecosystem.config.cjs && pm2 save
// Secrets are NOT read here. Node loads them itself with --env-file, so they never end up in PM2's dump file.
const path = require("node:path");

const appDir = path.resolve(__dirname, "../../apps/web");

module.exports = {
  apps: [
    {
      name: "tanvi",
      cwd: appDir,
      script: require.resolve("next/dist/bin/next", { paths: [appDir] }),
      // Listen on localhost only; Nginx is the only public entry point (it sets X-Forwarded-For).
      args: "start -H 127.0.0.1 -p 3000",
      node_args: "--env-file=/etc/tanvi/tanvi.env",
      // One process. Rate limits and sessions live in PostgreSQL, so cluster mode would also be safe,
      // but each extra process costs ~200-400 MB of RAM.
      exec_mode: "fork",
      instances: 1,
      env: { NODE_ENV: "production" },
      max_memory_restart: "1G",
      restart_delay: 5000,
      kill_timeout: 10000,
      time: true,
    },
  ],
};
