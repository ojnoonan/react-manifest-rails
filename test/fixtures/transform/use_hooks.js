// render: Counter {"start":4}
const useCounter = (start) => {
  const [n, setN] = React.useState(start);
  return [n, () => setN(n + 1)];
};
function Counter(props) {
  const [n] = useCounter(props.start);
  return <b>{n}</b>;
}
