// render: Rx {"s":"<b>x</b>"}
const TAG = /<[^>]+>/g;
const GT = /a > b < c/;
const Rx = (props) => <div>{props.s.replace(TAG, "") + String(GT.test("a > b < c"))}</div>;
