const fs = require("fs");
const crypto = require("crypto");
const os = require("os");
const { spawn } = require("child_process");

const memoryMegabytes = Number(process.env.MEM_MB || "512");
const memory = crypto.randomBytes(memoryMegabytes * 1024 * 1024);
const memoryChecksum = crypto.createHash("sha256").update(memory).digest("hex");
const bootId = fs.readFileSync("/proc/sys/kernel/random/boot_id", "utf8").trim();
const counterFile = "/tmp/work/counter";
fs.mkdirSync("/tmp/work", { recursive: true });

const terminal = spawn("script", ["-qfc", "bash --norc --noprofile -i", "/dev/null"], {
  stdio: ["pipe", "pipe", "ignore"],
});
let terminalOutput = "";
terminal.stdout.on("data", (chunk) => {
  terminalOutput = (terminalOutput + chunk.toString()).replace(/\r/g, "").slice(-8192);
});

let tick = 0;
let memoryIntact = true;
let previousWall = Date.now() / 1000;
let previousMonotonic = performance.now() / 1000;

setInterval(() => {
  tick += 1;
  const terminalAnswered = tick === 1 || terminalOutput.includes(`\ntick-${tick - 1}\n`);
  terminal.stdin.write(`echo tick-${tick}\n`);
  fs.writeFileSync(counterFile, String(tick), { flush: true });
  if (tick % 30 === 0) {
    memoryIntact = crypto.createHash("sha256").update(memory).digest("hex") === memoryChecksum;
  }
  const wall = Date.now() / 1000;
  const monotonic = performance.now() / 1000;
  console.log(
    JSON.stringify({
      n: tick,
      pid: process.pid,
      boot_id: bootId,
      hostname: os.hostname(),
      wall: Number(wall.toFixed(3)),
      wall_step: Number((wall - previousWall).toFixed(3)),
      mono_step: Number((monotonic - previousMonotonic).toFixed(3)),
      pty_ok: terminalAnswered,
      mem_mb: memoryMegabytes,
      mem_ok: memoryIntact,
      file_counter: Number(fs.readFileSync(counterFile, "utf8")),
    }),
  );
  previousWall = wall;
  previousMonotonic = monotonic;
}, 1000);
