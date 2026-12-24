import ms from "ms";

export const parseDurationMs = (expr) => {
  const n = ms(expr);
  return typeof n === "number" && Number.isFinite(n) ? (n | 0) : -1;
};

export const formatDurationLong = (millis) => String(ms(millis, { long: true }));
