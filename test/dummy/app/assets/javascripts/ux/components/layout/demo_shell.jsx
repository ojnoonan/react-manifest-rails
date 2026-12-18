// components/layout/demo_shell.jsx
// App shell for the native runtime (config.app_shell): provides one context to every mounted component.

const DemoShellContext = React.createContext("no shell");

const DemoShell = (props) => (
  <DemoShellContext.Provider value={props.label}>{props.children}</DemoShellContext.Provider>
);
