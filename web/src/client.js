import { AudioSendQueue } from "/audio-send-queue.js";
import { invitationPath } from "/invite-link.js";

const $ = id => document.getElementById(id);
const screen = /^\/screen\/([0-9a-f-]{36})$/i.exec(location.pathname);
const invite = screen || /^\/r\/([0-9a-f-]{36})$/i.exec(location.pathname);
const isDisplay = !!screen;
const token = location.hash.slice(1);
const validInvite = !!invite && /^[A-Za-z0-9_-]{43}$/.test(token);
let socket, identity, room, joined = false, following = true, microphone = false, micGeneration = 0;
let media, context, worklet, gain, audioSender, ackTimer, joinTimer;
let captions = [], generation, sequence = 0;
const seen = new Set();
const status = text => { $("connection").textContent = text; };
const message = text => { $("message").textContent = text; $("message").hidden = !text; };
$("join-form").hidden = !validInvite; $("no-invitation").hidden = validInvite;
if (isDisplay) {
  document.body.classList.add("display-mode");
  $("name").value = "Shared screen";
  $("join-button").textContent = "Show conversation";
  $("join-title").textContent = "Show the conversation here.";
  $("join-description").textContent = "Keep this screen open to follow the translated conversation. Use a phone to speak.";
  $("join-name-label").textContent = "Display name";
}
$("invitation-form").addEventListener("submit", event => {
  event.preventDefault();
  const path = invitationPath($("invitation-link").value, location.origin);
  if (path) location.assign(path);
  else { $("invitation-error").textContent = "Paste a complete invitation from this Family Translator room."; $("invitation-error").hidden = false; }
});
if (!isDisplay) try { $("name").value = sessionStorage.getItem("family-name") || ""; } catch { /* storage unavailable */ }
function send(packet) {
  if (socket?.readyState !== WebSocket.OPEN) return false;
  socket.send(JSON.stringify({ type: "packet", packet })); return true;
}
function scrollBottom() { if (following) $("transcript").scrollTop = $("transcript").scrollHeight; }
function setFollowing(value) { following = value; $("follow").textContent = value ? "Following live ↓" : "Follow live ↓"; scrollBottom(); }
function resetTranscript() { captions = []; seen.clear(); sequence = 0; $("transcript").replaceChildren($("empty")); $("empty").hidden = false; }
function language(text) { return /[áéíóöőúüű]/i.test(text) || /\b(az|egy|hogy|nem|igen|köszönöm|szia|vagy|és|ez)\b/i.test(text) ? "HU" : "EN"; }
function append(fragment) {
  if (fragment.source !== "translation" || !fragment.text) return;
  const key = `${fragment.origin?.streamID || ""}:${fragment.source}:${fragment.id}`;
  if (seen.has(key)) return; seen.add(key);
  let last = captions.findLast(c => c.stream === fragment.origin?.streamID);
  if (!last || fragment.startMilliseconds < last.start || fragment.startMilliseconds - last.end > 1500 || /[.!?]\s*$/.test(last.text)) {
    const row = document.createElement("article"); row.className = "caption";
    const badge = document.createElement("span"); badge.className = "language";
    const content = document.createElement("div"); content.className = "caption-content";
    const speaker = document.createElement("div"); speaker.className = "speaker"; speaker.textContent = fragment.origin?.name || "Conversation";
    const words = document.createElement("div"); words.className = "words"; content.append(speaker, words); row.append(badge, content);
    last = { stream: fragment.origin?.streamID, start: fragment.startMilliseconds, text: "", end: 0, row, badge, words }; captions.push(last);
    captions.sort((a, b) => a.start - b.start);
    const next = captions[captions.indexOf(last) + 1]; $("transcript").insertBefore(row, next?.row || null);
  }
  last.text += fragment.text; last.end = fragment.endMilliseconds; last.words.textContent = last.text.trim();
  last.badge.textContent = language(last.text); last.badge.classList.toggle("hu", last.badge.textContent === "HU");
  $("empty").hidden = true;
  while (captions.length > 250) captions.shift().row.remove();
  if (seen.size > 1500) seen.delete(seen.values().next().value);
  scrollBottom();
}
function updatePeople(people) {
  $("members").textContent = `${people.length} devices connected`;
  const me = people.find(p => p.identity.id.toLowerCase() === identity?.id.toLowerCase());
  const active = people.find(p => p.microphone === "live" || p.microphone === "connecting");
  if (!microphone && active && active.identity.id.toLowerCase() !== identity?.id.toLowerCase()) {
    $("mic-help").textContent = `${active.identity.name} is listening. Take microphone pauses theirs; Start microphone keeps both listening.`;
  } else if (!microphone) $("mic-help").textContent = "You can read without sharing audio.";
  if (worklet && me?.microphone === "off") stopMic(false);
}
function receive(packet) {
  if (packet.welcome) {
    clearTimeout(joinTimer); const snapshot = packet.welcome._0; generation = snapshot.generation; resetTranscript();
    for (const event of snapshot.history) append(event.fragment); sequence = snapshot.sequence;
    joined = true; $("join-panel").hidden = true; $("conversation").hidden = false; $("room-name").textContent = snapshot.room.name;
    $("mic-status").textContent = `${identity.name}'s microphone is off`;
    document.activeElement?.blur(); window.scrollTo(0, 0);
    status("Connected"); message(""); updatePeople(snapshot.participants); $("microphone").disabled = isDisplay; $("take-microphone").disabled = isDisplay; setFollowing(true);
  } else if (packet.participants) updatePeople(packet.participants._0);
  else if (packet.translationProvider) {
    const provider = packet.translationProvider._0;
    message(provider ? "" : "Translation has not started. Someone using the Family Translator app on a phone or Mac must start it. Browser guests can read and use their microphones once translation is ready.");
  }
  else if (packet.transcript) {
    const { generation: current, event } = packet.transcript;
    if (current === generation && event.sequence > sequence) { sequence = event.sequence; append(event.fragment); }
  } else if (packet.reset) { generation = packet.reset._0; resetTranscript(); }
  else if (packet.microphoneReady) beginCapture(packet.microphoneReady._0);
  else if (packet.microphoneStopped) { stopMic(false); if (packet.microphoneStopped._0) message(packet.microphoneStopped._0); }
  else if (packet.audioAcknowledged) audioSender?.acknowledge(packet.audioAcknowledged._0);
  else if (packet.end) { message(packet.end._0); leave(false); }
}
$("join-form").addEventListener("submit", event => {
  event.preventDefault(); if (!validInvite) return;
  const name = $("name").value.trim().replace(/[\x00-\x1f\x7f]/g, "").slice(0, 32); if (!name) return;
  if (!isDisplay) try { sessionStorage.setItem("family-name", name); } catch { /* storage unavailable */ }
  socket?.close(); joined = false; $("join-button").disabled = true; status("Joining…"); message("");
  socket = new WebSocket(`${location.protocol === "https:" ? "wss:" : "ws:"}//${location.host}/api/rooms/${invite[1]}/socket`, ["family-translator-v1", `invite.${token}`]);
  const current = socket;
  joinTimer = setTimeout(() => { if (!joined) { message("Could not join. Keep the host app open and ask for a fresh invitation."); current.close(); } }, 15000);
  current.addEventListener("message", event => {
    if (socket !== current) return;
    try {
      const envelope = JSON.parse(event.data);
      if (envelope.type === "connected") { identity = { id: envelope.peerID, name }; room = envelope.room; send({ hello: { version: 1, roomID: room.id, identity } }); }
      else if (envelope.type === "packet") receive(envelope.packet);
    } catch { message("The connection sent an invalid message. Please rejoin."); leave(false); }
  });
  current.addEventListener("close", () => {
    if (socket !== current) return;
    clearTimeout(joinTimer); stopMic(false); joined = false; status("Disconnected"); $("join-button").disabled = false; $("microphone").disabled = true; $("take-microphone").disabled = true;
    $("join-panel").hidden = false; $("conversation").hidden = true;
    if (!$("message").textContent) message("The room has ended or the connection was lost. Ask the host for a current invitation, then join again.");
  });
  current.addEventListener("error", () => { message("Could not connect. Keep the host app open and check the invitation."); });
});
async function startMic(exclusive = false) {
  if (isDisplay || !joined || microphone) return;
  microphone = true; const current = ++micGeneration; $("microphone").disabled = true; $("take-microphone").disabled = true; message(""); $("mic-status").textContent = "Starting your microphone…";
  let myContext, stream;
  try {
    if (!navigator.mediaDevices?.getUserMedia || !window.AudioWorkletNode) throw new Error("This browser cannot share audio. You can still read the conversation.");
    myContext = new AudioContext(); context = myContext; await myContext.resume();
    if (!microphone || current !== micGeneration || !joined) return;
    stream = await navigator.mediaDevices.getUserMedia({ audio: { channelCount: 1, echoCancellation: true, noiseSuppression: true, autoGainControl: true } });
    if (!microphone || current !== micGeneration || !joined) { stream.getTracks().forEach(t => t.stop()); return; }
    media = stream; await myContext.audioWorklet.addModule("/audio-worklet.js");
    if (!microphone || current !== micGeneration || !joined) return;
    send(exclusive ? { microphoneTake: {} } : { microphoneRequest: { _0: true } });
    $("mic-status").textContent = "Waiting for the host…";
    ackTimer = setTimeout(() => { if (microphone && !worklet) { stopMic(); message("The host could not start this microphone. Please try again."); } }, 20000);
  } catch (error) {
    if (current !== micGeneration) return;
    stopMic(); message(error.name === "NotAllowedError" ? "Allow microphone access to contribute audio. You can keep reading with it off." : error.message || "The microphone could not start.");
  } finally {
    if (current !== micGeneration) { stream?.getTracks().forEach(t => t.stop()); myContext?.close().catch(() => {}); }
  }
}
function beginCapture(streamID) {
  if (!microphone || !media || !context || !joined || worklet) { send({ microphoneRequest: { _0: false } }); return; }
  clearTimeout(ackTimer);
  try {
    worklet = new AudioWorkletNode(context, "family-microphone"); gain = context.createGain(); gain.gain.value = 0;
    context.createMediaStreamSource(media).connect(worklet); worklet.connect(gain).connect(context.destination);
  } catch {
    stopMic(); message("The microphone could not start in this browser. You can keep reading the conversation."); return;
  }
  const captureGeneration = micGeneration;
  audioSender = new AudioSendQueue({
    streamID,
    send: ({ id, streamID, bytes }) => {
      let binary = ""; for (const byte of bytes) binary += String.fromCharCode(byte);
      if (!send({ audio: { id, streamID, samples: btoa(binary) } })) throw new Error("Disconnected");
    },
    onFailure: reason => {
      if (captureGeneration !== micGeneration) return;
      stopMic();
      message(reason === "send-failed"
        ? "The room connection ended. Rejoin to share audio again."
        : reason === "invalid-audio"
          ? "The browser could not capture microphone audio. Tap Start microphone to try again."
          : "Audio paused while waiting for the translation device to catch up. Keep that app open, then tap Start microphone to retry.");
    },
  });
  worklet.port.onmessage = event => {
    if (microphone && captureGeneration === micGeneration) audioSender?.enqueue(new Uint8Array(event.data));
  };
  $("microphone").disabled = false; $("take-microphone").disabled = false; $("microphone").classList.add("active"); $("microphone").textContent = "Mute microphone";
  $("mic-status").textContent = `${identity.name}'s microphone is live`; $("mic-help").textContent = "Audio is sent to the host for translation. Take microphone to pause other devices.";
}
function stopMic(notify = true) {
  micGeneration++; microphone = false; audioSender?.stop(); audioSender = null; clearTimeout(ackTimer);
  worklet?.disconnect(); worklet = null; gain?.disconnect(); gain = null; media?.getTracks().forEach(t => t.stop()); media = null;
  context?.close().catch(() => {}); context = null;
  if (notify) send({ microphoneRequest: { _0: false } });
  $("microphone").disabled = !joined; $("take-microphone").disabled = !joined || isDisplay; $("microphone").classList.remove("active"); $("microphone").textContent = "Start microphone";
  $("mic-status").textContent = identity ? `${identity.name}'s microphone is off` : "Your microphone is off"; $("mic-help").textContent = "You can read without sharing audio.";
}
function leave(clear = true) { stopMic(); clearTimeout(joinTimer); socket?.close(); if (clear) message("You left the conversation."); }
$("microphone").addEventListener("click", () => microphone ? stopMic() : startMic());
$("take-microphone").addEventListener("click", () => microphone ? send({ microphoneTake: {} }) : startMic(true));
$("leave").addEventListener("click", () => leave());
$("follow").addEventListener("click", () => setFollowing(true));
$("transcript").addEventListener("wheel", () => setFollowing(false), { passive: true });
$("transcript").addEventListener("touchmove", () => setFollowing(false), { passive: true });
document.addEventListener("visibilitychange", () => { if (document.hidden && microphone) { stopMic(); message("Your microphone paused while this page was in the background. Tap Start microphone when you return."); } });
window.addEventListener("pagehide", () => leave(false));
