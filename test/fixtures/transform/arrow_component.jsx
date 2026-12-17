// render: ArrowComponent {"name":"Ada","items":["a","b"]}
const ArrowComponent = ({ name, items }) => (
  <div className="arrow">
    <h1>Hello {name}</h1>
    <ul>{items.map((i) => <li key={i}>{i}</li>)}</ul>
  </div>
);
