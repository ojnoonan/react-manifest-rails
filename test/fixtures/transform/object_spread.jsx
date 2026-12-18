// render: Spread {"extra":"e"}
const base = { a: 1, b: 2 };
const Spread = ({ extra }) => { const m = { ...base, extra }; return <pre>{JSON.stringify(m)}</pre>; };
