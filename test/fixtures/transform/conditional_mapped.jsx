// render: Cond {"show":true,"rows":[1,2,3]}
const Cond = ({ show, rows }) => (
  <div>
    {show ? <span>on</span> : <span>off</span>}
    {show && rows.map((r) => <p key={r}>{r}</p>)}
    {!show && null}
  </div>
);
