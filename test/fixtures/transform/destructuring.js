// render: Destr {}
const { first, second = 2 } = { first: 1 };
let [x, y] = [10, 20];
const Destr = () => React.createElement("div", null, String(first + second + x + y));
