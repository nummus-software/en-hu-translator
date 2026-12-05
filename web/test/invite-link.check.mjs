import assert from "node:assert/strict";
import { test } from "node:test";
import { invitationPath } from "../src/invite-link.js";

const origin = "https://family-translator.cooperative-code.workers.dev";
const path = "/r/12345678-1234-1234-1234-123456789abc";
const secret = "a".repeat(43);

test("opens only same-origin, complete invitations without sending the secret to the server", () => {
  assert.equal(invitationPath(origin + path + "#" + secret, origin), path + "#" + secret);
  for (const link of [
    origin + path,
    origin + path + "#short",
    origin + path + "?key=public#" + secret,
    "https://other.example" + path + "#" + secret,
    origin + "/app.js#" + secret,
    origin.replace("https://", "https://user:password@") + path + "#" + secret,
  ]) assert.equal(invitationPath(link, origin), null, link);
});
