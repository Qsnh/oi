// Fixture "variant B" for replay: a stricter policy and a context trimmer.
oi.registerPrompt("strict", "Never run network commands. Prefer read-only investigation before edits.");
oi.on("before_tool", ({ name, input }) => {
  if (name === "bash" && /\b(curl|wget|git\s+push)\b/.test(input.command ?? "")) return { deny: "network commands are disabled" };
});
// keep only the first message plus the last 4 (a crude context budget)
oi.on("before_model", ({ messages }) => {
  if (messages.length <= 5) return;
  return { messages: [messages[0], ...messages.slice(-4)] };
});
