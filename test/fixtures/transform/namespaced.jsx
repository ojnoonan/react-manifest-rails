// render: NamespacedUser {}
const Forms = {
  Input: (p) => <input name={p.name} />,
  Group: { Label: (p) => <label>{p.text}</label> }
};
const Foo = { Bar: { Baz: () => <i>baz</i> } };
const NamespacedUser = () => (
  <form>
    <Forms.Input name="n" />
    <Forms.Group.Label text="lbl" />
    <Foo.Bar.Baz />
  </form>
);
