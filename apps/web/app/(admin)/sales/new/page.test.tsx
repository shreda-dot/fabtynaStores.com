// @vitest-environment jsdom
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import { accountingApi, customersApi, productsApi, stockApi } from "@/lib/api";
import NewSalePage from "./page";

vi.mock("next/navigation", () => ({ useRouter: () => ({ push: vi.fn() }) }));
vi.mock("@/lib/api", () => ({
  accountingApi: { listPaymentAccounts: vi.fn() },
  customersApi: { listPage: vi.fn() },
  productsApi: { list: vi.fn() },
  stockApi: { list: vi.fn() },
  salesApi: {},
}));

afterEach(() => {
  cleanup();
  vi.clearAllMocks();
  localStorage.clear();
});

it("keeps a customer across channels and displays wholesale stock as crates and loose units", async () => {
  vi.mocked(customersApi.listPage).mockResolvedValue({
    items: [{ id: "customer-1", name: "Ada", type: "RETAIL", phone: null, email: null, creditLimitKobo: "0" }],
    nextCursor: null,
  });
  vi.mocked(productsApi.list).mockResolvedValue([{
    id: "product-1", name: "Trophy", sku: null, category: "BEER", packName: "crate",
    unitsPerPack: 12, saleChannel: "BOTH", retailPriceKobo: "100", wholesalePriceKobo: "1200",
    averageCostKobo: "0", reorderLevelUnits: 0, deletedAt: null,
    createdAt: "2026-01-01T00:00:00.000Z", updatedAt: "2026-01-01T00:00:00.000Z",
  }]);
  vi.mocked(stockApi.list).mockResolvedValue([{
    productId: "product-1", productName: "Trophy", sku: null, packName: "crate", unitsPerPack: 12,
    active: true, averageCostKobo: "0", retailPriceKobo: "100", wholesalePriceKobo: "1200",
    totalUnits: 515, byLocation: [{ location: "WAREHOUSE", quantityUnits: 515 }],
    worthAtCostKobo: "0", retailWorthKobo: "0", wholesaleWorthKobo: "0", reorderLevelUnits: 0, lowStock: false,
  }]);
  vi.mocked(accountingApi.listPaymentAccounts).mockResolvedValue([]);

  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <NewSalePage />
    </QueryClientProvider>,
  );
  await screen.findByRole("option", { name: "Ada" });
  fireEvent.change(screen.getByLabelText("Customer"), { target: { value: "customer-1" } });
  fireEvent.change(screen.getByLabelText("Channel"), { target: { value: "WHOLESALE" } });
  expect((screen.getByLabelText("Customer") as HTMLSelectElement).value).toBe("customer-1");
  expect(screen.getByRole("option", { name: "Trophy — 42 crates, 11 units in stock" })).toBeTruthy();
  fireEvent.change(screen.getByLabelText("Product"), { target: { value: "product-1" } });
  expect(screen.getByText("42 crates, 11 units available")).toBeTruthy();
});
