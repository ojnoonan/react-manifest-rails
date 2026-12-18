// render: LegacyEs6 {"label":"L"}
class LegacyEs6 extends React.Component {
  constructor(props) {
    super(props);
    this.state = { n: 1 };
  }
  render() {
    return <p data-n={this.state.n}>{this.props.label}</p>;
  }
}
LegacyEs6.defaultProps = { label: "default" };
