// CSV-Zellen für Tabellenprogramme sicher schreiben.

/**
 * Eine Zelle in Anführungszeichen. Texte, die ein Tabellenprogramm als Formel
 * lesen würde (Beginn mit = + - @ oder Tabulator/Zeilenumbruch), bekommen ein
 * Hochkomma vorangestellt und bleiben damit reiner Text. Zahlen bleiben Zahlen.
 */
export function csvCell(value: string | number): string {
  let text = String(value);
  const isNumber = typeof value === "number" || /^-?\d+([.,]\d+)?$/.test(text);
  if (!isNumber && /^[=+\-@\t\r\n]/.test(text)) text = `'${text}`;
  return `"${text.replace(/"/g, '""')}"`;
}
