// Joins one private Realtime channel and prints "ok" or "refused".
// Env: REF, PK, TOKEN (the user's access token), TOPIC. Used by playgroups_rls.sh.
const { REF, PK, TOKEN, TOPIC } = process.env;
const ws = new WebSocket(`wss://${REF}.supabase.co/realtime/v1/websocket?apikey=${PK}&vsn=1.0.0`);
const done = (word) => { console.log(word); process.exit(0); };
setTimeout(() => done("timeout"), 15000);
ws.onerror = () => done("socket error");
ws.onopen = () => ws.send(JSON.stringify({
  topic: `realtime:${TOPIC}`, event: "phx_join", ref: "1", join_ref: "1",
  payload: { access_token: TOKEN, config: { private: true, broadcast: {}, presence: { key: "", enabled: true }, postgres_changes: [] } },
}));
ws.onmessage = (m) => {
  const msg = JSON.parse(m.data);
  if (msg.event !== "phx_reply" || msg.ref !== "1") return;
  done(msg.payload.status === "ok" ? "ok" : "refused");
};
