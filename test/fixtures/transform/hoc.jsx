// render: Wrapped {"msg":"hoc"}
function withBorder(Component) {
  return function WithBorder(props) {
    return <div className="border"><Component {...props} /></div>;
  };
}
const Base = ({ msg }) => <p>{msg}</p>;
const Wrapped = withBorder(Base);
