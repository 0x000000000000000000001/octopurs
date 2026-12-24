export const formatLine = (orderId) => (digest) => (totalCents) => () => {
  return `[order] id=${orderId} hash=${digest} total=${totalCents}c`;
};
