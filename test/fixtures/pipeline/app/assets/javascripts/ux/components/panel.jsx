const Panel = () => <section><Button label="p" /></section>;
Panel.propTypes = { title: PropTypes.string, kind: PropTypes.shape({}) };
Panel.defaultProps = { title: "x" };
