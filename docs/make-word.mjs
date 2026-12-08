#!/usr/bin/env node
// 把公众号 Markdown 稿转成 Word（.docx）
//
//   node docs/make-word.mjs                       # 用默认稿子与默认图目录
//   node docs/make-word.mjs 稿子.md 输出.docx --img-base /path/配图
//
// 支持本稿用到的全部元素：# / ## 标题、段落、行内 `代码` 与 **加粗**、
// ``` 围栏代码块（灰底等宽）、Markdown 表格（表头加粗带底纹）、![图注](图片)。
// 依赖 docx npm 包：npm install --prefix /tmp/docxenv docx（或任意目录，设 DOCX_LIB）。
import fs from "node:fs";
import path from "node:path";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const DOCX_LIB = process.env.DOCX_LIB || "/tmp/docxenv/node_modules";
const {
  Document, Packer, Paragraph, TextRun, Table, TableRow, TableCell,
  ImageRun, HeadingLevel, AlignmentType, ShadingType, WidthType, BorderStyle,
} = require(DOCX_LIB + "/docx");

// ---------- 参数 ----------
const args = process.argv.slice(2).filter(a => !a.startsWith("--"));
const imgBaseFlag = process.argv.indexOf("--img-base");
const MD = args[0] || "docs/公众号-在NAS上运行OpenCode.md";
const OUT = args[1] || MD.replace(/\.md$/, ".docx");
const IMG_BASE = imgBaseFlag > -1
  ? process.argv[imgBaseFlag + 1]
  : "/root/软件应用工程区/技术文档-发布源/公众号发布/配图/opencode-nas";

// ---------- 字体 ----------
const F_HEAD = { ascii: "Calibri", hAnsi: "Calibri", eastAsia: "微软雅黑" };
const F_BODY = { ascii: "Calibri", hAnsi: "Calibri", eastAsia: "宋体" };
const F_CODE = { ascii: "Consolas", hAnsi: "Consolas", eastAsia: "微软雅黑" };

// ---------- PNG 尺寸（读 IHDR）----------
function pngSize(buf) {
  return { width: buf.readUInt32BE(16), height: buf.readUInt32BE(20) };
}

// ---------- 行内解析：`code` 与 **bold** ----------
function inlineRuns(text, base = {}) {
  const runs = [];
  const re = /(`[^`]+`|\*\*[^*]+\*\*)/g;
  let last = 0, m;
  while ((m = re.exec(text))) {
    if (m.index > last) runs.push(new TextRun({ text: text.slice(last, m.index), ...base }));
    const tok = m[0];
    if (tok.startsWith("`")) {
      runs.push(new TextRun({ text: tok.slice(1, -1), font: F_CODE, size: base.size ?? 21, color: "B3261E" }));
    } else {
      runs.push(new TextRun({ text: tok.slice(2, -2), bold: true, ...base }));
    }
    last = m.index + tok.length;
  }
  if (last < text.length) runs.push(new TextRun({ text: text.slice(last), ...base }));
  return runs;
}

const bodyPara = (text) => new Paragraph({
  spacing: { after: 140, line: 380 },
  children: inlineRuns(text, { font: F_BODY, size: 22, color: "222222" }),
});

const codePara = (line) => new Paragraph({
  shading: { type: ShadingType.CLEAR, fill: "F4F6F8" },
  spacing: { after: 0, line: 300 },
  indent: { left: 200, right: 200 },
  children: [new TextRun({ text: line || " ", font: F_CODE, size: 18, color: "1F2937" })],
});

const captionPara = (text) => new Paragraph({
  alignment: AlignmentType.CENTER,
  spacing: { before: 60, after: 200 },
  children: [new TextRun({ text, font: F_BODY, size: 18, color: "6B7280" })],
});

// ---------- 图片 ----------
function imageBlock(mdPath, caption) {
  const rel = mdPath.replace(/^!\[[^\]]*\]\(|\)$/g, "");
  const file = fs.existsSync(rel) ? rel : path.join(IMG_BASE, path.basename(rel));
  if (!fs.existsSync(file)) {
    return [captionPara(`[图片缺失：${rel}]`)];
  }
  const buf = fs.readFileSync(file);
  const { width, height } = pngSize(buf);
  const targetW = 560;                       // ≈15cm @96dpi
  const targetH = Math.round(height * targetW / width);
  return [
    new Paragraph({
      alignment: AlignmentType.CENTER,
      spacing: { before: 120, after: 40 },
      children: [new ImageRun({ type: "png", data: buf, transformation: { width: targetW, height: targetH } })],
    }),
    captionPara(caption),
  ];
}

// ---------- 表格 ----------
function mdTable(lines) {
  const rows = lines.map(l => l.replace(/^\||\|$/g, "").split("|").map(c => c.trim()));
  const header = rows[0];
  const body = rows.slice(2);               // 跳过分隔行
  const mk = (cells, isHead) => new TableRow({
    children: cells.map(c => new TableCell({
      shading: isHead ? { type: ShadingType.CLEAR, fill: "EEF3FB" } : undefined,
      margins: { top: 60, bottom: 60, left: 100, right: 100 },
      children: [new Paragraph({
        spacing: { after: 0, line: 300 },
        children: inlineRuns(c, { font: isHead ? { ...F_BODY } : F_BODY, size: 20, bold: isHead, color: "1F2937" }),
      })],
    })),
  });
  return new Table({
    width: { size: 100, type: WidthType.PERCENTAGE },
    columnWidths: header.map(() => Math.floor(9360 / header.length)),
    borders: {
      top: { style: BorderStyle.SINGLE, size: 4, color: "C9D3E0" },
      bottom: { style: BorderStyle.SINGLE, size: 4, color: "C9D3E0" },
      left: { style: BorderStyle.SINGLE, size: 4, color: "C9D3E0" },
      right: { style: BorderStyle.SINGLE, size: 4, color: "C9D3E0" },
      insideHorizontal: { style: BorderStyle.SINGLE, size: 4, color: "C9D3E0" },
      insideVertical: { style: BorderStyle.SINGLE, size: 4, color: "C9D3E0" },
    },
    rows: [mk(header, true), ...body.map(r => mk(r, false))],
  });
}

// ---------- 主解析 ----------
const lines = fs.readFileSync(MD, "utf8").split("\n");
const children = [];
let i = 0, inFence = false, fence = [], inTable = [], tableMode = false;

for (const raw of lines) {
  const line = raw.replace(/\s+$/, "");

  if (inFence) {
    if (line.startsWith("```")) {
      children.push(...fence.map(codePara));
      fence = []; inFence = false;
    } else fence.push(line);
    continue;
  }
  if (line.startsWith("```")) { inFence = true; fence = []; continue; }

  if (line.startsWith("|")) {            // 表格行收集
    inTable.push(line);
    tableMode = true;
    continue;
  }
  if (tableMode) {                        // 表格结束 → 输出
    children.push(mdTable(inTable));
    children.push(new Paragraph({ spacing: { after: 140 }, children: [] }));
    inTable = []; tableMode = false;
  }

  if (!line.trim()) continue;

  if (line.startsWith("# ")) {
    children.push(new Paragraph({
      heading: HeadingLevel.TITLE,
      alignment: AlignmentType.CENTER,
      spacing: { after: 240 },
      children: [new TextRun({ text: line.slice(2), font: F_HEAD, size: 40, bold: true, color: "1B2751" })],
    }));
  } else if (line.startsWith("## ")) {
    children.push(new Paragraph({
      heading: HeadingLevel.HEADING_1,
      spacing: { before: 300, after: 160 },
      children: [new TextRun({ text: line.slice(3), font: F_HEAD, size: 28, bold: true, color: "1B2751" })],
    }));
  } else {
    const img = line.match(/^!\[([^\]]*)\]\(([^)]+)\)$/);
    if (img) children.push(...imageBlock(line, img[1]));
    else children.push(bodyPara(line));
  }
}
if (tableMode && inTable.length) children.push(mdTable(inTable));
if (inFence && fence.length) children.push(...fence.map(codePara));

// ---------- 输出 ----------
const doc = new Document({
  creator: "泡泡猫",
  title: "在 NAS 上运行 OpenCode：一条固定的路",
  styles: { default: { document: { run: { font: F_BODY, size: 22 } } } },
  sections: [{
    properties: { page: { margin: { top: 1440, bottom: 1440, left: 1440, right: 1440 } } },
    children,
  }],
});

const buf = await Packer.toBuffer(doc);
fs.writeFileSync(OUT, buf);
console.log(`✔ 已生成 ${OUT}（${(buf.length / 1024).toFixed(0)} KB）`);
console.log(`  段落级元素 ${children.length} 个，图片目录 ${IMG_BASE}`);
