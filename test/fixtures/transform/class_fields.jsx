// render: ClassFields {"x":1}
class ClassFields extends React.Component {
  static defaultProps = { x: 0 };
  state = { y: 5 };
  handle = () => this.state.y;
  render() { return <div>{this.props.x + this.handle()}</div>; }
}
