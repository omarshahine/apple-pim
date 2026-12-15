import { availabilityValues } from "./schemas.js";

/** Checks that do not require permissions or live PIM data, shared by preview and execution. */
export function validateMutation(tool, args) {
  const required = (key) => {
    if (typeof args[key] !== "string" || !args[key].trim()) {
      throw new Error(`${key} is required for ${tool} ${args.action}`);
    }
  };
  const array = (key) => {
    if (!Array.isArray(args[key]) || !args[key].length) throw new Error(`${key} array is required and cannot be empty`);
  };
  if (["update", "delete", "complete", "set_flag", "move_subtask", "set_section", "set_tags", "move", "reply", "save_attachment"].includes(args.action)) required("id");
  if (tool === "mail" && ["update", "batch_update"].includes(args.action) && !["read", "flagged", "junk"].some((key) => args[key] !== undefined)) {
    throw new Error("No updates specified: pass read, flagged or junk");
  }
  if (args.action === "create") {
    if (tool === "calendar" || tool === "reminder") required("title");
    if (tool === "calendar") required("start");
  }
  if (tool === "calendar" && ["create", "update"].includes(args.action)) {
    if (args.allDay !== undefined && typeof args.allDay !== "boolean") throw new Error("allDay must be a boolean");
    if (args.availability !== undefined && !availabilityValues.includes(args.availability)) {
      throw new Error(`Invalid availability (expected ${availabilityValues.join(", ")})`);
    }
  }
  if (args.action === "batch_create") {
    const key = tool === "calendar" ? "events" : "reminders";
    array(key);
    // The native batch command owns indexed per-row validation and partial success.
  }
  if (["batch_complete", "batch_delete", "batch_update"].includes(args.action)) {
    array("ids");
  }
  if (args.action === "send") {
    const to = Array.isArray(args.to) ? args.to : [args.to];
    if (!to.length || to.some((value) => typeof value !== "string" || !value.trim())) throw new Error("At least one recipient (to) is required for send");
    required("subject");
    required("body");
  }
  if (args.action === "reply") required("body");
  if (args.action === "move") required("toMailbox");
  if (args.action === "add_subtask") { required("parentId"); required("title"); }
  if (args.action === "move_subtask" && Boolean(args.parentId) === Boolean(args.topLevel)) throw new Error("Pass exactly one of parentId or topLevel: true for reminder move_subtask");
  if (args.action === "set_section") required("section");
  if (args.action === "set_tags") {
    const add = args.addTags ?? [], remove = args.removeTags ?? [];
    if (!Array.isArray(add) || !Array.isArray(remove) || !add.length && !remove.length) throw new Error("addTags and/or removeTags are required");
  }
}
