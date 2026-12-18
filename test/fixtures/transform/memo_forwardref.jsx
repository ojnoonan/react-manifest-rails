// render: MemoThing {"t":"memo"}
const Inner = React.forwardRef((props, ref) => <div ref={ref}>{props.t}</div>);
const MemoThing = React.memo(function MemoThing(props) { return <Inner t={props.t} />; });
