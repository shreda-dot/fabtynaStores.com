import { expect, it, vi } from "vitest";
import { listAllActiveCustomers } from "./customers.api";

it("loads every page of active customers", async () => {
  const listPage = vi.fn()
    .mockResolvedValueOnce({ items: [{ id: "one" }], nextCursor: "next" })
    .mockResolvedValueOnce({ items: [{ id: "two" }], nextCursor: null });
  const customers = await listAllActiveCustomers({ listPage });
  expect(customers.map((customer) => customer.id)).toEqual(["one", "two"]);
  expect(listPage).toHaveBeenLastCalledWith({ includeDeleted: false, limit: 200, cursor: "next" });
});
