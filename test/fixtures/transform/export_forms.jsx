// render: Exported {}
export const Exported = () => <div>exported</div>;
export function ExportedFn() { return <i />; }
export class ExportedCls { }
const local = 1;
export { local };
export default function DefaultExported() { return <b />; }
