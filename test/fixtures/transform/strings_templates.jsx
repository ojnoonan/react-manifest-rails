// render: Strs {"n":"N"}
const note = "<Foo> is not a tag";
const Strs = (props) => <div title="<Foo>">{`<Foo>${props.n}</Foo>`}{note}{'<Bar />'}</div>;
