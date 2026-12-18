// Render cases run in mini_racer against MaterialUI (original vs shaken). Output is plain strings so Ruby can diff. From bench/spikes/umd/cases.js.
function runCases(M0, names) {
  const touched = {}; let cur = null;
  const M = new Proxy(M0, { get(t, k) { if (cur && typeof k === "string") touched[cur].add(k); return t[k]; } });
  const h = React.createElement, R = ReactDOMServer.renderToStaticMarkup;
  const T = (props, ...kids) => props;
  const theme = () => M.createTheme({ palette: { primary: { main: "#123456" }, mode: "light" }, spacing: 6 });
  const themed = (el) => h(M.ThemeProvider, { theme: theme() }, el);
  const tableOf = (cell) => h(M.TableContainer, null, h(M.Table, null, h(M.TableHead, null, h(M.TableRow, null, h(M.TableCell, null, "H"))), h(M.TableBody, null, h(M.TableRow, null, cell || h(M.TableCell, { align: "right" }, "c")))));
  const ThemeProbe = () => { const t = M.useTheme(); return h("i", null, t.palette.primary.main + "|" + t.spacing(2) + "|" + t.breakpoints.up("md")); };
  const MqProbe = () => h("i", null, String(M.useMediaQuery("(min-width:600px)")));
  const overrides = {
    Box: () => h(M.Box, { sx: { p: 2, color: "primary.main", display: { xs: "none", md: "block" } } }, "x"),
    Typography: () => h(M.Typography, { variant: "h5", gutterBottom: true }, "Title"),
    Button: () => h(M.Button, { variant: "contained", color: "secondary", size: "small", disabled: false }, "Go"),
    IconButton: () => h(M.IconButton, { "aria-label": "close", size: "small" }, "x"),
    Paper: () => h(M.Paper, { elevation: 4, square: true }, "p"),
    Stack: () => h(M.Stack, { spacing: 2, direction: "row" }, h("b", null, "1"), h("b", null, "2")),
    TextField: () => h(M.TextField, { label: "Name", helperText: "help", defaultValue: "v", size: "small", error: true }),
    CircularProgress: () => h(M.CircularProgress, { size: 20, variant: "determinate", value: 40 }),
    Tooltip: () => h(M.Tooltip, { title: "tip", placement: "top" }, h("span", null, "hover")),
    Chip: () => h(M.Chip, { label: "chip", color: "primary", variant: "outlined" }),
    Select: () => h(M.FormControl, null, h(M.InputLabel, null, "L"), h(M.Select, { value: "a", label: "L", onChange() {} }, h(M.MenuItem, { value: "a" }, "A"))),
    MenuItem: () => h(M.MenuItem, { value: 1, selected: true }, "m"),
    Divider: () => h(M.Divider, { textAlign: "left" }, "or"),
    FormControl: () => h(M.FormControl, { fullWidth: true, error: true }, h(M.FormHelperText, null, "oops")),
    Alert: () => h(M.Alert, { severity: "warning" }, h(M.AlertTitle, null, "T"), "msg"),
    Grid: () => h(M.Grid, { container: true, spacing: 2 }, h(M.Grid, { item: true, xs: 6 }, "a"), h(M.Grid, { item: true, xs: 6 }, "b")),
    Collapse: () => h(M.Collapse, { in: true }, "c"),
    FormControlLabel: () => h(M.FormControlLabel, { control: h(M.Checkbox, { defaultChecked: true }), label: "chk" }),
    Checkbox: () => h(M.Checkbox, { checked: true, size: "small", onChange() {} }),
    Tab: () => h(M.Tabs, { value: 0 }, h(M.Tab, { label: "One" }), h(M.Tab, { label: "Two" })),
    Tabs: () => h(M.Tabs, { value: 1, variant: "fullWidth" }, h(M.Tab, { label: "One" }), h(M.Tab, { label: "Two" })),
    Autocomplete: () => h(M.Autocomplete, { options: ["a", "b"], value: "a", renderInput: (p) => h(M.TextField, p) }),
    List: () => h(M.List, { dense: true }, h(M.ListItem, null, h(M.ListItemIcon, null, "i"), h(M.ListItemText, { primary: "P", secondary: "S" })), h(M.ListSubheader, null, "sub")),
    ListItemButton: () => h(M.List, null, h(M.ListItemButton, { selected: true }, h(M.ListItemText, { primary: "P" }))),
    ToggleButtonGroup: () => h(M.ToggleButtonGroup, { value: "a", exclusive: true }, h(M.ToggleButton, { value: "a" }, "A"), h(M.ToggleButton, { value: "b" }, "B")),
    ButtonGroup: () => h(M.ButtonGroup, { variant: "outlined" }, h(M.Button, null, "A"), h(M.Button, null, "B")),
    RadioGroup: () => h(M.RadioGroup, { value: "a" }, h(M.FormControlLabel, { value: "a", control: h(M.Radio), label: "A" })),
    Table: () => tableOf(),
    TableCell: () => tableOf(),
    TableSortLabel: () => tableOf(h(M.TableCell, null, h(M.TableSortLabel, { active: true, direction: "desc" }, "s"))),
    AppBar: () => h(M.AppBar, { position: "static" }, "bar"),
    ClickAwayListener: () => h(M.ClickAwayListener, { onClickAway() {} }, h("div", null, "inside")),
    Dialog: () => h(M.Dialog, { open: true, disablePortal: true, disableScrollLock: true }, h(M.DialogTitle, null, "T"), h(M.DialogContent, null, h(M.DialogContentText, null, "txt")), h(M.DialogActions, null, h(M.Button, null, "ok"))),
    InputAdornment: () => h(M.TextField, { InputProps: { endAdornment: h(M.InputAdornment, { position: "end" }, "$") } }),
    InputBase: () => h(M.InputBase, { placeholder: "ph", defaultValue: "v" }),
    LinearProgress: () => h(M.LinearProgress, { variant: "determinate", value: 30 }),
    Snackbar: () => h(M.Snackbar, { open: true, message: "snack" }),
    Stepper: () => h(M.Stepper, { activeStep: 1 }, h(M.Step, null, h(M.StepLabel, null, "A")), h(M.Step, null, h(M.StepLabel, null, "B"))),
    Switch: () => h(M.Switch, { checked: true, onChange() {} }),
    ThemeProvider: () => themed(h(M.Box, { sx: { color: "primary.main", p: 3 } }, "t")),
    Accordion: () => h(M.Accordion, { defaultExpanded: true }, h(M.AccordionSummary, null, "S"), h(M.AccordionDetails, null, "D")),
    Card: () => h(M.Card, null, h(M.CardHeader, { title: "t", subheader: "s" })),
    CssBaseline: () => themed(h(M.CssBaseline)),
    GlobalStyles: () => h(M.GlobalStyles, { styles: { body: { margin: 1 } } }),
    Popover: () => h(M.Popover, { open: false }, "p"),
    Portal: () => h(M.Portal, { disablePortal: true }, h("div", null, "port")),
    Skeleton: () => h(M.Skeleton, { variant: "rectangular", width: 10, height: 10 }),
    Avatar: () => h(M.Avatar, { alt: "A", src: "/a.png" }),
    Link: () => h(M.Link, { href: "#", underline: "hover" }, "l"),
    FormLabel: () => h(M.FormLabel, { required: true }, "fl"),
    InputLabel: () => h(M.FormControl, null, h(M.InputLabel, { shrink: true }, "il")),
    // non-components
    alpha: () => [M.alpha("#ff0000", 0.5), M.alpha("rgb(1,2,3)", 0.2)].join(),
    getContrastRatio: () => String(M.getContrastRatio("#000", "#fff")),
    createTheme: () => JSON.stringify(theme()),
    createFilterOptions: () => JSON.stringify(M.createFilterOptions({ matchFrom: "any" })(["apple", "banana", "grape"], { inputValue: "ap", getOptionLabel: (o) => o })),
    styled: () => { const S = M.styled("div")({ color: "red", "&:hover": { color: "blue" } }); return R(h(S, null, "s")); },
    useTheme: () => R(themed(h(ThemeProbe))),
    useMediaQuery: () => R(h(MqProbe)),
  };
  const out = {};
  for (const n of names) {
    cur = n; touched[n] = new Set([n]);
    try {
      if (typeof M[n] === "undefined") { out[n] = "UNDEFINED"; continue; }
      const f = overrides[n];
      const v = f ? f() : h(M[n], null, "x");
      out[n] = typeof v === "string" ? v : R(v);
    } catch (e) { out[n] = "ERR:" + String(e.message).slice(0, 120); }
  }
  for (const k in touched) touched[k] = [...touched[k]];
  return { out, touched };
}
