// render: Nested {}
function Nested() {
  const inner = 1;
  let more = 2;
  class Local { }
  if (true) { const block = 3; more += block; }
  return React.createElement("div", null, String(inner + more + (new Local() ? 1 : 0)));
}
