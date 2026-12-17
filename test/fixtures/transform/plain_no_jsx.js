// render: PlainNoJsx {"a":2}
const double = (x) => x * 2;
function PlainNoJsx(props) {
  return React.createElement("b", null, String(double(props.a)));
}
