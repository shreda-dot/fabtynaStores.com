// @vitest-environment jsdom
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import { accountingApi, debtorsApi } from "@/lib/api";
import DebtorsPage from "./page";

vi.mock("@/lib/api", () => ({
  accountingApi: { listPaymentAccounts: vi.fn() },
  debtorsApi: { list: vi.fn(), recordPayment: vi.fn() },
}));

afterEach(cleanup);

it("toggles each debtor's sales independently without losing an entered payment", async () => {
  vi.mocked(debtorsApi.list).mockResolvedValue({
    items: ["Alice", "Bob"].map((name) => ({
      id: name.toLowerCase(),
      name,
      phone: null,
      type: "CUSTOMER",
      balanceKobo: "10000",
      oldestUnpaidDate: null,
      sales: [{
        id: `sale-${name.toLowerCase()}`,
        reference: `${name} sale`,
        soldAt: "2026-01-01T12:00:00.000Z",
        totalKobo: "10000",
        paidKobo: "0",
        balanceDueKobo: "10000",
        lines: [],
        daysOutstanding: 1,
      }],
    })),
    grandTotalKobo: "20000",
    nextCursor: null,
  });
  vi.mocked(accountingApi.listPaymentAccounts).mockResolvedValue([]);

  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <DebtorsPage />
    </QueryClientProvider>,
  );

  const alice = await screen.findByRole("button", { name: "Show sales for Alice" });
  const bob = screen.getByRole("button", { name: "Show sales for Bob" });
  expect(alice.getAttribute("aria-expanded")).toBe("false");
  expect(screen.queryByRole("link", { name: "Alice sale" })).toBeNull();
  expect(screen.getByText("Alice")).toBeTruthy();
  expect(screen.getAllByText("Total owed")).toHaveLength(2);
  expect(screen.getAllByText("No phone · 1 unpaid sale")[0]!.closest("[hidden]")).toBeTruthy();
  fireEvent.click(screen.getByText("Alice"));
  expect(alice.getAttribute("aria-expanded")).toBe("true");
  expect(screen.getByRole("link", { name: "Alice sale" })).toBeTruthy();
  expect(screen.getAllByText("No phone · 1 unpaid sale")[0]!.closest("[hidden]")).toBeNull();
  expect(screen.getByRole("link", { name: "View customer profile" }).getAttribute("href")).toBe("/customers/alice");
  expect(screen.queryByRole("link", { name: "Bob sale" })).toBeNull();
  fireEvent.click(screen.getByRole("button", { name: "Record payment" }));
  const amount = screen.getByLabelText("Payment amount") as HTMLInputElement;
  fireEvent.change(amount, { target: { value: "25" } });
  fireEvent.click(screen.getAllByText("Total owed")[0]!);
  expect(screen.queryByRole("link", { name: "Alice sale" })).toBeNull();
  fireEvent.click(bob);
  expect(screen.getByRole("link", { name: "Bob sale" })).toBeTruthy();
  fireEvent.click(screen.getByRole("button", { name: "Show sales for Alice" }));
  expect((screen.getByLabelText("Payment amount") as HTMLInputElement).value).toBe("25");
});
