// ===== 1. Connect to Supabase =====
const db = supabase.createClient(SUPABASE_URL, SUPABASE_KEY);
const $ = (id) => document.getElementById(id);   // short helper

// ===== 2. The data we show (the "state") =====
let me = null;          // my user id
let roomId = null;
let state = null;       // room, people, items, bids, messages, deals
let channel = null;     // live update connection
let clockOffset = 0;    // server time minus my device time
let editingId = null;   // item being edited
let lastExpire = 0;

// ===== 3. Small helpers =====
function toast(text) {
  $("toast").textContent = text;
  $("toast").hidden = false;
  clearTimeout(toast.t);
  toast.t = setTimeout(() => ($("toast").hidden = true), 4000);
}

// Call a database function and show any error.
async function call(name, args) {
  const { data, error } = await db.rpc(name, args);
  if (error) { toast(error.message); return { ok: false }; }
  if (roomId) refresh();
  return { ok: true, data };
}
const act = (name, args = {}) => call(name, { p_room: roomId, ...args });

// Make an element. textContent keeps user text from running as code.
function el(tag, text) {
  const node = document.createElement(tag);
  node.textContent = text;
  return node;
}
function button(text, onClick) {
  const b = el("button", text);
  b.onclick = onClick;
  return b;
}

// ===== 4. Sign in without email =====
async function signIn() {
  let { data } = await db.auth.getSession();
  if (!data.session) {
    const res = await db.auth.signInAnonymously();
    if (res.error) return toast(res.error.message);
    data = res.data;
  }
  me = data.session.user.id;

  const before = Date.now();
  const t = await db.rpc("server_time");
  if (t.data) clockOffset = new Date(t.data) - (before + Date.now()) / 2;

  $("roomCode").value = new URLSearchParams(location.search).get("room") || "";
  const saved = localStorage.getItem("roomId");
  if (saved && !$("roomCode").value) enterRoom(saved);
}

// ===== 5. Create, join, leave =====
$("createBtn").onclick = async () => {
  const res = await call("create_room", { p_name: $("username").value });
  if (res.ok) enterRoom(res.data);
};
$("joinBtn").onclick = async () => {
  const res = await call("join_room", { p_code: $("roomCode").value, p_name: $("username").value });
  if (res.ok) enterRoom(res.data);
};

async function enterRoom(id) {
  roomId = id;
  localStorage.setItem("roomId", id);
  $("lobby").hidden = true;
  $("room").hidden = false;

  // Whenever any of our room's rows change, load again.
  channel = db.channel("room-" + id);
  for (const table of ["rooms", "participants", "items", "bids", "messages", "transactions"]) {
    const column = table === "rooms" ? "id" : "room_id";
    channel.on("postgres_changes", { event: "*", schema: "public", table, filter: `${column}=eq.${id}` }, refresh);
  }
  channel.subscribe();
  await refresh();
}

function exitRoom(message) {
  if (channel) db.removeChannel(channel);
  channel = roomId = state = null;
  localStorage.removeItem("roomId");
  history.replaceState(null, "", location.pathname);
  $("room").hidden = true;
  $("lobby").hidden = false;
  if (message) toast(message);
}
$("leaveBtn").onclick = async () => { await act("leave_room"); exitRoom(); };
$("copyBtn").onclick = async () => {
  const link = `${location.origin}${location.pathname}?room=${state.room.code}`;
  try { await navigator.clipboard.writeText(link); toast("Link copied"); }
  catch { prompt("Copy this link:", link); }
};

// ===== 6. Load everything for this room =====
let loading = false, again = false;
async function refresh() {
  if (!roomId) return;
  if (loading) { again = true; return; }   // load once more afterwards
  loading = true;
  const id = roomId;
  const q = (table) => db.from(table).select("*").eq("room_id", id);
  const results = await Promise.all([
    db.from("rooms").select("*").eq("id", id),
    q("participants").order("username"),
    q("items").neq("status", "removed").order("id"),
    q("bids").order("id", { ascending: false }).limit(200),
    q("messages").order("id", { ascending: false }).limit(100),
    q("transactions"),
  ]);
  loading = false;
  if (id === roomId && !results.some((r) => r.error)) {
    const [rooms, people, items, bids, messages, deals] = results.map((r) => r.data);
    const room = rooms[0];
    if (!room) exitRoom("You are no longer in this room");
    else if (room.status === "closed") exitRoom("The Host closed the room");
    else { state = { room, people, items, bids, messages: messages.reverse(), deals }; render(); }
  }
  if (again) { again = false; refresh(); }
}

// ===== 7. Draw the screen =====
const activeItem = () => state.items.find((i) => i.status === "active");

function render() {
  const { room, people, items, bids, messages } = state;
  const host = room.host_id === me;
  const item = activeItem();

  $("codeText").textContent = room.code;
  $("statusText").textContent = room.status;
  $("hostPanel").hidden = !host;

  // current item
  $("itemName").textContent = item ? item.name : "Waiting for the next item";
  $("itemDesc").textContent = item ? item.description : "";
  $("itemImage").hidden = !item?.image_url;
  if (item?.image_url) $("itemImage").src = item.image_url;
  $("startPrice").textContent = item ? `Starting price: ${item.start_price} · Step: ${item.min_increment}` : "";
  $("highBid").textContent = item ? (item.current_bid ?? "No bids yet") : "";
  $("highBidder").textContent = item?.current_bidder_name ? "Leader: " + item.current_bidder_name : "";
  $("bidForm").hidden = !item || room.status !== "live";
  if (item) {
    $("bidAmount").placeholder = "At least " +
      (item.current_bid ? item.current_bid + item.min_increment : item.start_price);
  }

  // timer settings (don't overwrite while the Host is typing)
  const saved = `${room.id} ${room.timer_enabled} ${room.timer_seconds}`;
  if ($("timerOn").dataset.saved !== saved) {   // only when the saved setting changes
    $("timerOn").dataset.saved = saved;
    $("timerOn").checked = room.timer_enabled;
    $("timerSecs").value = room.timer_seconds;
  }

  // participants
  $("peopleList").replaceChildren(...people.filter((p) => !p.removed).map((p) => {
    const li = el("li", p.username + (p.user_id === room.host_id ? " (Host)" : ""));
    if (host && p.user_id !== me) {
      li.append(button("Remove", () => act("remove_participant", { p_user: p.user_id })));
    }
    return li;
  }));

  // items and results
  $("itemList").replaceChildren(...items.map((i) => itemRow(i, host)));

  // chat
  const box = $("chatList");
  const atBottom = box.scrollHeight - box.scrollTop - box.clientHeight < 40;
  box.replaceChildren(...messages.map((m) => {
    const time = new Date(m.created_at).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
    const li = el("li", `${time} ${m.is_system ? "• " : m.username + ": "}${m.body}`);
    if (m.is_system) li.className = "muted";
    return li;
  }));
  if (atBottom) box.scrollTop = box.scrollHeight;

  // bid history
  $("bidList").replaceChildren(...bids.filter((b) => item && b.item_id === item.id)
    .map((b) => el("li", `${b.username}: ${b.amount}`)));
  drawTimer();
}

function itemRow(item, host) {
  const li = el("li", `${item.name} — ${item.status}`);
  if (host && ["pending", "unsold"].includes(item.status)) {
    li.append(button("Start", () => act("start_item", { p_item: item.id })));
    if (item.status === "pending") li.append(button("Edit", () => editItem(item)));
    li.append(button("Remove", () => act("remove_item", { p_item: item.id })));
  }
  const deal = state.deals.find((d) => d.item_id === item.id);
  if (!deal) return li;

  const { buyer_state: b, seller_state: s } = deal;
  let status = "Transaction completed";
  if (b === "cancelled" || s === "cancelled") status = "Transaction cancelled";
  else if (b === "pending" && s === "pending") status = "Pending buyer and seller confirmation";
  else if (b === "pending") status = "Pending buyer confirmation";
  else if (s === "pending") status = "Pending seller confirmation";
  li.append(el("div", `Winner: ${deal.buyer_name} · Price: ${deal.price} · Seller: ${deal.seller_name}`));
  li.append(el("div", status + (deal.note ? ` (${deal.note})` : "")));

  const finished = status === "Transaction completed" || status === "Transaction cancelled";
  for (const side of ["buyer", "seller"]) {
    if (finished || deal[side + "_id"] !== me) continue;
    const respond = (p_state, p_note = null) =>
      act("respond_deal", { p_item: item.id, p_side: side, p_state, p_note });
    const row = el("div", "");
    if (deal[side + "_state"] === "pending") {
      row.append(button(side === "buyer" ? "Confirm purchase" : "Confirm sale", () => respond("confirmed")));
    }
    row.append(button("Cancel / report", () => {
      const note = prompt("What is the problem?");
      if (note !== null) respond("cancelled", note);
    }));
    li.append(row);
  }
  return li;
}

// ===== 8. Countdown (display only; the server decides) =====
function drawTimer() {
  const item = state && activeItem();
  let text = "";
  if (item && item.remaining_seconds !== null) text = `Paused: ${item.remaining_seconds}s`;
  else if (item?.ends_at) {
    const left = Math.max(0, Math.ceil((new Date(item.ends_at) - (Date.now() + clockOffset)) / 1000));
    text = left + "s";
    if (left === 0 && Date.now() - lastExpire > 2000) {
      lastExpire = Date.now();
      act("expire_item");
    }
  }
  $("timer").textContent = text;
}
setInterval(drawTimer, 250);
setInterval(refresh, 5000);   // backup in case a live update is missed

// ===== 9. Forms and buttons =====
$("bidForm").onsubmit = async (e) => {
  e.preventDefault();
  const res = await act("place_bid", { p_item: activeItem().id, p_amount: Number($("bidAmount").value) });
  if (res.ok) $("bidAmount").value = "";
};
$("chatForm").onsubmit = async (e) => {
  e.preventDefault();
  const res = await act("send_message", { p_body: $("chatInput").value });
  if (res.ok) $("chatInput").value = "";
};

document.querySelectorAll("[data-auction]").forEach((b) => {
  b.onclick = () => {
    const action = b.dataset.auction;
    if (["end", "close"].includes(action) && !confirm("Are you sure?")) return;
    act("set_auction", { p_action: action });
  };
});
document.querySelectorAll("[data-timer]").forEach((b) => {
  b.onclick = () => act("timer_control", { p_action: b.dataset.timer });
});
$("soldBtn").onclick = () => act("end_bidding", { p_sold: true });
$("unsoldBtn").onclick = () => act("end_bidding", { p_sold: false });
$("nextBtn").onclick = () => {
  const next = state.items.find((i) => i.status === "pending");
  if (next) act("start_item", { p_item: next.id });
  else toast("No more items");
};
$("saveTimer").onclick = () =>
  act("update_settings", { p_enabled: $("timerOn").checked, p_seconds: Number($("timerSecs").value) });

// ===== 10. Add / edit items =====
function editItem(item) {
  editingId = item.id;
  $("formTitle").textContent = "Edit item";
  $("fName").value = item.name;
  $("fDesc").value = item.description;
  $("fStart").value = item.start_price;
  $("fInc").value = item.min_increment;
  $("formTitle").scrollIntoView({ behavior: "smooth" });
}
$("itemForm").onreset = () => { editingId = null; $("formTitle").textContent = "Add item"; };

$("itemForm").onsubmit = async (e) => {
  e.preventDefault();
  let image = null;
  const file = $("fImage").files[0];
  if (file) {
    const path = `${roomId}/${crypto.randomUUID()}`;
    const up = await db.storage.from("item-images").upload(path, file);
    if (up.error) return toast(up.error.message);
    image = db.storage.from("item-images").getPublicUrl(path).data.publicUrl;
  }
  const res = await act("save_item", {
    p_item: editingId, p_name: $("fName").value, p_desc: $("fDesc").value,
    p_image: image, p_start: Number($("fStart").value), p_inc: Number($("fInc").value),
  });
  if (res.ok) $("itemForm").reset();
};

signIn();