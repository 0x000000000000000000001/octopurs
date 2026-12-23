export const appendLine = (line) => () => {
  if (typeof document !== "undefined") {
    const el = document.getElementById("app");
    if (el) {
      if (el.textContent === "Connecting to Go gateway...") {
        el.textContent = line;
      } else {
        el.textContent += "\n" + line;
      }
      return;
    }
  }
  console.log(line);
};
