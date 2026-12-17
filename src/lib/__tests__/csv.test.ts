import { describe, expect, it } from "vitest";
import { csvCell } from "../csv";

describe("csvCell", () => {
  it("entschärft Teamnamen, die wie eine Formel beginnen", () => {
    expect(csvCell("=HYPERLINK(\"http://x\")")).toBe(`"'=HYPERLINK(""http://x"")"`);
    expect(csvCell("+1+1")).toBe(`"'+1+1"`);
    expect(csvCell("@SUM(A1)")).toBe(`"'@SUM(A1)"`);
    expect(csvCell("-cmd|x")).toBe(`"'-cmd|x"`);
  });

  it("lässt Zahlen und normale Texte unverändert", () => {
    expect(csvCell(-50)).toBe(`"-50"`);
    expect(csvCell("-12.5")).toBe(`"-12.5"`);
    expect(csvCell("Team Blitz")).toBe(`"Team Blitz"`);
  });
});
