#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 WakeUp 风格的 .bin 课表文件转换成「简课表」可导入的 JSON 备份。

该工具的产出必须能原样通过 App 的 ScheduleDataValidator.parseBackupJson 校验，
因此所有约束（activeWeeks 取值/去重、id 唯一、scheduleSetId 必须存在、
timeSlots 数量上限等）都在这里提前落实，避免用户导入时才报错。

用法:
    python tools/bin_to_backup.py <输入.bin> [输出.json]

不指定输出路径时，默认写到输入文件同目录的 schedule_backup_<表名>.json。
"""

from __future__ import annotations

import argparse
import datetime as _dt
import hashlib
import json
import re
import sys
from pathlib import Path

# 与 lib/utils/constants.dart、lib/services/schedule_data_validator.dart 保持一致。
MAX_WEEK_COUNT = 25
MAX_TIME_SLOTS = 48
DEFAULT_DURATION = 2          # 每门课固定占 2 节（连堂），由用户确认
DEFAULT_REMINDER_MINUTES = 15  # .bin 没有提醒字段，沿用 App 默认值
TIME_PATTERN = re.compile(r"^(?:[01]\d|2[0-3]):[0-5]\d$")


class ConvertError(Exception):
    """转换失败，消息可直接展示给用户。"""


# --------------------------------------------------------------------------
# 读取与识别
# --------------------------------------------------------------------------

def read_json_lines(path: Path) -> list[object]:
    """逐行读取并解析 JSON。

    .bin 实际是「每行一个 JSON 值」的文本；空行和 BOM 需要容忍。
    """
    raw = path.read_bytes()
    # 去掉 UTF-8 BOM，否则第一行解析会失败。
    if raw.startswith(b"\xef\xbb\xbf"):
        raw = raw[3:]
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise ConvertError(f"文件不是 UTF-8 文本: {exc}") from exc

    values: list[object] = []
    for lineno, line in enumerate(text.splitlines(), start=1):
        line = line.strip()
        if not line:
            continue
        try:
            values.append(json.loads(line))
        except json.JSONDecodeError as exc:
            raise ConvertError(f"第 {lineno} 行不是有效 JSON: {exc}") from exc
    if not values:
        raise ConvertError("文件为空或没有任何 JSON 内容")
    return values


def classify(values: list[object]) -> dict[str, object]:
    """按内容特征识别每一行的用途，而不是依赖固定行号。

    这样即使导出来源增减了行（例如省略配置行），也能正确解析。
    """
    found: dict[str, object] = {"configs": [], "tables": [], "time_slots": [], "courses": [], "items": []}

    def sample(seq: object) -> dict | None:
        if isinstance(seq, list) and seq and isinstance(seq[0], dict):
            return seq[0]
        return None

    for value in values:
        first = sample(value)
        if first is not None:
            keys = set(first.keys())
            if {"courseName"} & keys:
                found["courses"] = value
            elif {"startNode", "day"} & keys and "startWeek" in keys:
                found["items"] = value
            elif {"startTime", "endTime", "node"} <= keys:
                found["time_slots"] = value
            elif {"tableName"} & keys or {"startDate"} & keys:
                found["tables"].append(value)
            continue
        if isinstance(value, dict):
            keys = set(value.keys())
            if {"tableName"} & keys or {"startDate"} & keys:
                found["tables"].append(value)
            else:
                found["configs"].append(value)

    return found


# --------------------------------------------------------------------------
# 字段换算
# --------------------------------------------------------------------------

def parse_color(raw: object, fallback: int = 0xFF4CAF50) -> int:
    """'#ffff1744' -> 0xffff1744（ARGB 整数）。"""
    if isinstance(raw, int):
        # 部分导出会直接给负数（Java int）或正整数。
        return raw & 0xFFFFFFFF
    if isinstance(raw, str):
        text = raw.strip().lstrip("#")
        if len(text) == 6:            # RRGGBB -> 补上不透明 alpha
            text = "ff" + text
        if len(text) == 8:
            try:
                return int(text, 16) & 0xFFFFFFFF
            except ValueError:
                pass
    return fallback


def stable_id(*parts: object) -> str:
    """生成稳定且唯一的 id，便于重复导入时结果一致。"""
    digest = hashlib.sha256("|".join(str(p) for p in parts).encode("utf-8"))
    return digest.hexdigest()[:32]


def weeks_from_range(start: int, end: int, step: int, max_week: int) -> list[int]:
    """精简方言 startWeek/endWeek/step -> 具体周次列表。"""
    if step < 1:
        step = 1
    if start < 1:
        start = 1
    if end < start:
        return []
    if end > max_week:
        end = max_week
    return list(range(start, end + 1, step))


def weeks_from_type(start: int, end: int, week_type: int, max_week: int) -> list[int]:
    """标准 WakeUp startWeek/endWeek/type（0全周/1单周/2双周）-> 具体周次列表。"""
    if start < 1:
        start = 1
    if end < start:
        return []
    if end > max_week:
        end = max_week
    if week_type == 1:
        return [w for w in range(start, end + 1) if w % 2 == 1]
    if week_type == 2:
        return [w for w in range(start, end + 1) if w % 2 == 0]
    return list(range(start, end + 1))


def parse_start_date(raw: object) -> tuple[_dt.date, bool]:
    """解析 '2026-8-31' 这类日期，并归一化到所在周的周一。

    返回 (日期, 是否发生了归一化)。课表的星期字段固定按周一到周日计算，
    学期边界若不是周一，整学期的周次都会错位。
    """
    if not isinstance(raw, str) or not raw.strip():
        today = _dt.date.today()
        return today - _dt.timedelta(days=today.weekday()), True

    text = raw.strip()
    parsed: _dt.date | None = None
    for fmt in ("%Y-%m-%d", "%Y/%m/%d", "%Y.%m.%d", "%Y%m%d"):
        try:
            parsed = _dt.datetime.strptime(text, fmt).date()
            break
        except ValueError:
            continue
    if parsed is None:
        raise ConvertError(f"无法解析学期开始日期: {raw!r}")

    monday = parsed - _dt.timedelta(days=parsed.weekday())
    return monday, monday != parsed


# --------------------------------------------------------------------------
# 主转换
# --------------------------------------------------------------------------

def convert(bin_path: Path) -> tuple[dict, list[str]]:
    values = read_json_lines(bin_path)
    found = classify(values)
    warnings: list[str] = []

    tables: list[dict] = found["tables"]                      # type: ignore[assignment]
    items: list[dict] = found["items"]                        # type: ignore[assignment]
    courses_meta: list[dict] = found["courses"]               # type: ignore[assignment]
    raw_slots: list[dict] = found["time_slots"]               # type: ignore[assignment]

    if not items:
        raise ConvertError("文件里没有找到任何上课安排（缺少 startNode/day/startWeek 字段）")

    if len(tables) > 1:
        warnings.append(
            f"文件含 {len(tables)} 个课表，当前仅支持导入第 1 个（其余被忽略）"
        )
    table = tables[0] if tables else {}

    table_name = str(table.get("tableName") or bin_path.stem or "导入课表")
    max_week = table.get("maxWeek")
    if not isinstance(max_week, int) or max_week < 1:
        max_week = MAX_WEEK_COUNT
    effective_max_week = min(max_week, MAX_WEEK_COUNT)
    if max_week > MAX_WEEK_COUNT:
        warnings.append(
            f"文件学期周数 {max_week} 超过 App 上限 {MAX_WEEK_COUNT}，已按 {MAX_WEEK_COUNT} 周截断"
        )

    semester_start, normalized = parse_start_date(table.get("startDate"))
    if normalized and table.get("startDate"):
        warnings.append(
            f"学期开始日 {table.get('startDate')} 不是周一，已归一化到 {semester_start.isoformat()}"
        )

    set_id = stable_id("scheduleSet", table_name)

    # --- 时间段 ---------------------------------------------------------
    # 过滤掉占位垃圾值：导出文件里超出实际节次的节点时间会退化成
    # 连续的短区间（如 21:25-21:30、22:45-22:50），不能作为真实作息。
    slots: list[dict] = []
    seen_periods: set[int] = set()
    for entry in raw_slots:
        if not isinstance(entry, dict):
            continue
        node = entry.get("node")
        start = str(entry.get("startTime") or "").strip()
        end = str(entry.get("endTime") or "").strip()
        if not isinstance(node, int) or node < 1 or node > MAX_TIME_SLOTS:
            continue
        if not TIME_PATTERN.match(start) or not TIME_PATTERN.match(end):
            continue
        if start == end or start == "00:00":
            continue
        if start >= end:            # 跨零点或无效区间，App 无法表达
            continue
        if node in seen_periods:
            continue
        seen_periods.add(node)
        slots.append({"period": node, "startTime": start, "endTime": end})

    slots.sort(key=lambda s: s["period"])
    # period 必须从 1 开始连续，否则课表的节次列会断开。
    if slots:
        remapped: list[dict] = []
        expected = 1
        for slot in slots:
            if slot["period"] != expected:
                break
            remapped.append(slot)
            expected += 1
        if len(remapped) != len(slots):
            warnings.append(
                f"时间段编号不连续，仅保留前 {len(remapped)} 个连续节次"
            )
        slots = remapped

    if not slots:
        raise ConvertError("文件里没有找到有效的时间段（时间格式或区间无效）")

    # 导出文件里超出实际使用的节点往往是填充值（21:25 之后的连续短区间），
    # 全量导入会让课表凭空多出十几节空行。这里按课程真正用到的最大结束节次（startNode + step - 1）截断，避免截短末节连堂（TOOL-01）。
    highest_used = 0
    for item in items:
        if isinstance(item, dict) and not item.get("ownTime"):
            node = item.get("startNode")
            has_week_type = "type" in item
            raw_dur = (
                item.get("stepDuration")
                if isinstance(item.get("stepDuration"), int)
                else (item.get("step") if has_week_type else DEFAULT_DURATION)
            )
            dur = raw_dur if isinstance(raw_dur, int) and raw_dur >= 1 else DEFAULT_DURATION
            if isinstance(node, int) and node >= 1:
                end_node = node + dur - 1
                if end_node > highest_used:
                    highest_used = end_node
    if highest_used > 0:
        trimmed = [s for s in slots if s["period"] <= highest_used]
        if len(trimmed) < len(slots):
            warnings.append(
                f"已忽略第 {highest_used + 1}-{slots[-1]['period']} 节：课程未使用，"
                "该区间疑似导出文件的填充值"
            )
        slots = trimmed

    if not slots:
        raise ConvertError("文件里没有找到课程实际使用的时间段")

    max_period = slots[-1]["period"]

    # --- 课程名 / 颜色索引 ----------------------------------------------
    meta_by_id: dict[int, dict] = {}
    for meta in courses_meta:
        if isinstance(meta, dict) and isinstance(meta.get("id"), int):
            meta_by_id[meta["id"]] = meta

    # --- 上课安排 -> Course --------------------------------------------
    courses: list[dict] = []
    used_ids: set[str] = set()
    dropped_own_time = 0
    dropped_overflow = 0
    clamped = 0

    for index, item in enumerate(items):
        if not isinstance(item, dict):
            continue

        # ownTime=true 表示该条使用自定义起止时间，与 App 的「节次」模型
        # 无法对应，导入会变成错误的节次，因此跳过并如实告知。
        if item.get("ownTime"):
            dropped_own_time += 1
            continue

        day = item.get("day")
        start_node = item.get("startNode")
        if not isinstance(day, int) or not 1 <= day <= 7:
            continue
        if not isinstance(start_node, int) or start_node < 1:
            continue
        if start_node > max_period:
            dropped_overflow += 1
            continue

        has_week_type = "type" in item
        raw_dur = (
            item.get("stepDuration")
            if isinstance(item.get("stepDuration"), int)
            else (item.get("step") if has_week_type else DEFAULT_DURATION)
        )
        duration = raw_dur if isinstance(raw_dur, int) and raw_dur >= 1 else DEFAULT_DURATION
        if start_node + duration - 1 > max_period:
            duration = max_period - start_node + 1
            clamped += 1
        if duration < 1:
            dropped_overflow += 1
            continue

        start_w = int(item.get("startWeek") or 1)
        end_w = int(item.get("endWeek") or effective_max_week)
        if has_week_type:
            weeks = weeks_from_type(
                start_w,
                end_w,
                int(item.get("type") or 0),
                effective_max_week,
            )
        else:
            weeks = weeks_from_range(
                start_w,
                end_w,
                int(item.get("step") or 1),
                effective_max_week,
            )
        if not weeks:
            continue

        meta = meta_by_id.get(item.get("id"), {})
        name = str(meta.get("courseName") or f"课程{item.get('id')}").strip()
        if not name:
            continue
        note = str(meta.get("note") or "").strip()

        course_id = stable_id(
            "course", name, day, start_node, duration, ",".join(map(str, weeks))
        )
        # id 必须全局唯一，极端情况下（同名字同节次不同周次）补一个序号。
        if course_id in used_ids:
            course_id = stable_id(course_id, index)
        used_ids.add(course_id)

        courses.append({
            "id": course_id,
            "name": name,
            "room": str(item.get("room") or "").strip(),
            "teacher": str(item.get("teacher") or "").strip(),
            "day": day,
            "startPeriod": start_node,
            "duration": duration,
            "activeWeeks": weeks,
            "colorValue": parse_color(meta.get("color")),
            "note": note,
            "scheduleSetId": set_id,
            "reminderMinutesBefore": DEFAULT_REMINDER_MINUTES,
        })

    if not courses:
        raise ConvertError("没有解析出任何可导入的课程")

    if dropped_own_time:
        warnings.append(
            f"跳过 {dropped_own_time} 条自定义时间(ownTime)的课程：该格式的任意起止时间"
            "无法映射到 App 的固定节次"
        )
    if dropped_overflow:
        warnings.append(
            f"跳过 {dropped_overflow} 条超出时间表范围的课程（起始节次 > {max_period}）"
        )
    if clamped:
        warnings.append(
            f"{clamped} 条课程因时长超出时间表被截短（原按 {DEFAULT_DURATION} 节计算）"
        )
    if len(tables) == 0:
        warnings.append("文件缺少课表配置，学期开始日已按今天所在周的周一生成，请在 App 内核对")

    backup = {
        "version": "2.0",
        "exportDate": _dt.datetime.now().replace(microsecond=0).isoformat(),
        "scheduleSets": [{
            "id": set_id,
            "name": table_name,
            "semesterStart": f"{semester_start.isoformat()}T00:00:00.000",
            "sortOrder": 0,
        }],
        "courses": courses,
        "timeSlots": slots,
    }
    return backup, warnings


# --------------------------------------------------------------------------
# 自查：按 App 的校验规则复核产出
# --------------------------------------------------------------------------

def self_check(backup: dict) -> list[str]:
    problems: list[str] = []

    sets = backup["scheduleSets"]
    set_ids = {s["id"] for s in sets}
    if len(set_ids) != len(sets):
        problems.append("scheduleSets.id 有重复")
    for s in sets:
        if not s["name"].strip():
            problems.append("scheduleSets.name 为空")
        _dt.datetime.fromisoformat(s["semesterStart"])  # 抛异常则说明格式非法

    seen_course_ids: set[str] = set()
    for c in backup["courses"]:
        name = c["name"]
        if not name.strip():
            problems.append("存在空课程名")
        if not c["id"].strip():
            problems.append(f"课程「{name}」id 为空")
        if c["id"] in seen_course_ids:
            problems.append(f"课程 id 重复: {c['id']}")
        seen_course_ids.add(c["id"])
        if c["scheduleSetId"] not in set_ids:
            problems.append(f"课程「{name}」的 scheduleSetId 找不到对应课表集")
        if not 1 <= c["day"] <= 7:
            problems.append(f"课程「{name}」day 越界: {c['day']}")
        if not 1 <= c["startPeriod"] <= MAX_TIME_SLOTS:
            problems.append(f"课程「{name}」startPeriod 越界")
        if not 1 <= c["duration"] <= MAX_TIME_SLOTS:
            problems.append(f"课程「{name}」duration 越界")
        weeks = c["activeWeeks"]
        if not weeks:
            problems.append(f"课程「{name}」activeWeeks 为空")
        if len(set(weeks)) != len(weeks):
            problems.append(f"课程「{name}」activeWeeks 有重复周次")
        for w in weeks:
            if not 1 <= w <= MAX_WEEK_COUNT:
                problems.append(f"课程「{name}」周次 {w} 超出 1-{MAX_WEEK_COUNT}")
        if not 0 <= c["colorValue"] <= 0xFFFFFFFF:
            problems.append(f"课程「{name}」颜色值越界")
        if not 0 <= c["reminderMinutesBefore"] <= 1440:
            problems.append(f"课程「{name}」提醒时间越界")

    slots = backup["timeSlots"]
    if not slots:
        problems.append("timeSlots 为空")
    if len(slots) > MAX_TIME_SLOTS:
        problems.append(f"timeSlots 数量超过 {MAX_TIME_SLOTS}")
    if len({s["period"] for s in slots}) != len(slots):
        problems.append("timeSlots.period 有重复")
    for s in slots:
        if not TIME_PATTERN.match(s["startTime"]) or not TIME_PATTERN.match(s["endTime"]):
            problems.append(f"时间段 {s['period']} 时间格式非法")
    if slots:
        max_period = max(s["period"] for s in slots)
        for c in backup["courses"]:
            if c["startPeriod"] + c["duration"] - 1 > max_period:
                problems.append(
                    f"课程「{c['name']}」结束节次超出时间表范围（最大 {max_period}）"
                )
    return problems


def main() -> int:
    parser = argparse.ArgumentParser(
        description="把 WakeUp 风格 .bin 课表转换为「简课表」JSON 备份"
    )
    parser.add_argument("input", help="输入 .bin 文件路径")
    parser.add_argument("output", nargs="?", help="输出 JSON 路径（可选）")
    args = parser.parse_args()

    bin_path = Path(args.input)
    if not bin_path.is_file():
        print(f"[错误] 找不到输入文件: {bin_path}", file=sys.stderr)
        return 1

    try:
        backup, warnings = convert(bin_path)
    except ConvertError as exc:
        print(f"[错误] {exc}", file=sys.stderr)
        return 1

    problems = self_check(backup)
    if problems:
        print("[错误] 产出未通过 App 导入校验:", file=sys.stderr)
        for p in problems:
            print(f"  - {p}", file=sys.stderr)
        return 1

    if args.output:
        out_path = Path(args.output)
    else:
        safe_name = re.sub(r'[\\/:*?"<>|]', "_", backup["scheduleSets"][0]["name"])
        out_path = bin_path.with_name(f"schedule_backup_{safe_name}.json")
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(
        json.dumps(backup, ensure_ascii=False, indent=2), encoding="utf-8"
    )

    course_count = len(backup["courses"])
    slot_count = len(backup["timeSlots"])
    set_name = backup["scheduleSets"][0]["name"]
    start = backup["scheduleSets"][0]["semesterStart"][:10]
    print(f"[完成] 已生成: {out_path}")
    print(f"       课表集: {set_name}    学期开始: {start}（周一）")
    print(f"       课程: {course_count} 门    时间段: {slot_count} 节（1-{backup['timeSlots'][-1]['period']}）")
    for w in warnings:
        print(f"[提示] {w}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
