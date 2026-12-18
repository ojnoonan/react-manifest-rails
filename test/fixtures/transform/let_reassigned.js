// render: LetRe {}
let counter = 0;
counter += 5;
function bump() { counter++; }
bump();
const LetRe = () => React.createElement("div", null, String(counter));
