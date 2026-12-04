/* eslint-disable @typescript-eslint/no-explicit-any */
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { supabase } from "@/integrations/supabase/client";

/** Loosely typed client for generic ERP grids/reports. */
export const db = supabase as any;

export type Role = "admin" | "store" | "management" | "viewer";

export function useSession() {
  return useQuery({
    queryKey: ["session"],
    queryFn: async () => {
      const { data } = await supabase.auth.getUser();
      return data.user ?? null;
    },
  });
}

export function useRole() {
  return useQuery({
    queryKey: ["my-role"],
    queryFn: async () => {
      const { data, error } = await db.rpc("ensure_profile", {});
      if (error) throw error;
      return (data as Role) ?? "viewer";
    },
    staleTime: 5 * 60 * 1000,
  });
}

export const canWrite = (role?: Role | null) => role === "admin" || role === "store";

/** Generic list query: `useRows("jobbers", ["jobbers"], q => q.order("code"))` */
export function useRows<T = any>(
  table: string,
  key: unknown[],
  build?: (q: any) => any,
  select = "*",
) {
  return useQuery({
    queryKey: key,
    queryFn: async () => {
      let q = db.from(table).select(select);
      if (build) q = build(q);
      const { data, error } = await q;
      if (error) throw error;
      return (data ?? []) as T[];
    },
  });
}

export type StockAsOfRow = { material_id: string; balance: number };

/**
 * Stock per material as it stood on a given date.
 *
 * Voucher forms must check availability at the voucher's own date, not today:
 * a dispatch written up three days late has to be compared with the stock that
 * was in the godown when the lorry left, or the form rejects a movement that
 * really happened. One call returns every material, so changing the date costs
 * a single round trip rather than one per line.
 */
export function useStockAsOf(
  scope: "WAREHOUSE" | "JOBBER" | "NONE",
  date: string,
  jobberId?: string,
  enabled = true,
) {
  return useQuery({
    // Only a jobber-scoped balance depends on the jobber, so selecting one must
    // not re-fetch the warehouse figures or flash the Available column.
    queryKey: ["stock-as-of", scope, date, scope === "JOBBER" ? (jobberId ?? "") : ""],
    queryFn: async () => {
      const { data, error } =
        scope === "WAREHOUSE"
          ? await db.rpc("warehouse_stock_asof", { _asof: date })
          : await db.rpc("jobber_stock_asof", { _jobber: jobberId, _asof: date });
      if (error) throw error;
      return (data ?? []) as StockAsOfRow[];
    },
    enabled: enabled && scope !== "NONE" && !!date && (scope !== "JOBBER" || !!jobberId),
    staleTime: 30 * 1000,
  });
}

export function useInvalidate() {
  const qc = useQueryClient();
  return (keys?: unknown[][]) => {
    if (!keys) {
      void qc.invalidateQueries();
      return;
    }
    keys.forEach((k) => void qc.invalidateQueries({ queryKey: k }));
  };
}
