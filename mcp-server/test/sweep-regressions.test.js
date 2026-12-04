import { it, expect, vi } from "vitest";
import { withAgentDX } from "../../lib/agent-dx.js";
import { handleCalendar } from "../../lib/handlers/calendar.js";
import { handleReminder } from "../../lib/handlers/reminder.js";
import { handleContact } from "../../lib/handlers/contact.js";
import { handleMail } from "../../lib/handlers/mail.js";
import { tools } from "../../lib/schemas.js";

it("advertises nonnegative integer reminder day bounds", () => {
  const schema = tools.find((tool) => tool.name === "reminder").inputSchema.properties;
  for (const key of ["lastDays", "nextDays"]) {
    expect(schema[key]).toMatchObject({ type: "integer", minimum: 0 });
  }
});

for (const [tool, handler, args] of [
  ["calendar", handleCalendar, { action: "create", title: "Sample" }],
  ["calendar", handleCalendar, { action: "delete" }],
  ["calendar", handleCalendar, { action: "batch_create", events: [] }],
  ["reminder", handleReminder, { action: "create" }],
  ["reminder", handleReminder, { action: "move_subtask", id: "sample" }],
  ["reminder", handleReminder, { action: "batch_complete", ids: [] }],
  ["contact", handleContact, { action: "update" }],
  ["mail", handleMail, { action: "send", to: [], subject: "Sample", body: "Sample" }],
  ["mail", handleMail, { action: "move", id: "sample" }],
  ["mail", handleMail, { action: "update", id: "sample" }],
  ["mail", handleMail, { action: "batch_update", ids: ["sample"] }],
]) {
  for (const dryRun of [true, false]) {
    it(`${tool} ${args.action} validates inputs (dryRun=${dryRun})`, async () => {
      const cli = vi.fn();
      await expect(withAgentDX(tool, handler)({ ...args, dryRun }, cli)).rejects.toThrow();
      expect(cli).not.toHaveBeenCalled();
    });
  }
}

it("preserves indexed partial failures for a mixed calendar batch", async () => {
  const events = [{ title: "Synthetic valid", start: "2030-06-10" }, { title: "Synthetic invalid", start: "" }];
  const result = { success: false, created: [{ title: "Synthetic valid" }], createdCount: 1, errors: [{ index: 1, error: "Invalid start date" }], errorCount: 1 };
  const cli = vi.fn().mockResolvedValue(result);
  await expect(withAgentDX("calendar", handleCalendar)({ action: "batch_create", events }, cli)).resolves.toEqual(result);
  expect(cli).toHaveBeenCalledWith("calendar-cli", ["batch-create", "--json", JSON.stringify(events)]);
});

for (const action of ["batch_complete", "batch_delete"]) {
  it(`preserves per-ID failures for mixed reminder ${action}`, async () => {
    const ids = ["synthetic-valid-id", ""];
    const result = { success: false, count: 1, errors: [{ id: "", error: "Reminder not found" }] };
    const cli = vi.fn().mockResolvedValue(result);
    await expect(withAgentDX("reminder", handleReminder)({ action, ids }, cli)).resolves.toEqual(result);
    expect(cli).toHaveBeenCalledWith("reminder-cli", [action.replace("_", "-"), "--json", JSON.stringify(ids)]);
  });
}
for (const dryRun of [true, false]) {
  it(`accepts an explicit false mail flag (dryRun=${dryRun})`, async () => {
    const cli = vi.fn().mockResolvedValue({ success: true });
    await expect(withAgentDX("mail", handleMail)({ action: "update", id: "sample", read: false, dryRun }, cli)).resolves.toBeDefined();
  });
  it(`accepts an explicit false flag for batch mail updates (dryRun=${dryRun})`, async () => {
    const cli = vi.fn().mockResolvedValue({ success: true });
    await expect(withAgentDX("mail", handleMail)({ action: "batch_update", ids: ["sample"], flagged: false, dryRun }, cli)).resolves.toBeDefined();
  });
}
for (const action of ["items", "search"]) {
  it(`forwards reminder ${action} bounds to the CLI before limiting`, async () => {
    const cli = vi.fn().mockResolvedValue({});
    await handleReminder({ action, query: "sample", lastDays: 2, nextDays: 3, limit: 1 }, cli);
    expect(cli.mock.calls[0][1]).toEqual(expect.arrayContaining(["--last-days", "2", "--next-days", "3"]));
  });
}
