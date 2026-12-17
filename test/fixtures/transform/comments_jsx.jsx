// render: Commented {}
// <Foo /> in a line comment
/* <Bar baz={1}>
   still a comment </Bar> */
const Commented = () => (
  <div>
    {/* <Baz /> jsx comment */}
    text // not a comment in JSX text
  </div>
);
