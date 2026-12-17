// render: OptNull {"o":{"a":{"b":"deep"}}}
const OptNull = ({ o, missing }) => <div>{o?.a?.b}{missing?.x ?? "fallback"}</div>;
