// render: AsyncComp {}
const load = async (x) => { const r = await Promise.resolve(x); return r; };
async function AsyncHelper() { return await load(1); }
const AsyncComp = () => <div>{typeof AsyncHelper}</div>;
