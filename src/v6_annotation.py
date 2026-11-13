"""Display-only overlays (considered vehicle, depth); never changes depth."""
from __future__ import annotations

from io import BytesIO
from typing import Any

import numpy as np
from PIL import Image, ImageDraw, ImageFont

VEHICLE_LABELS = {"car", "bus", "truck", "motorbike", "motorcycle", "bicycle"}
GREEN = (0, 200, 0)
WHITE = (255, 255, 255)


def considered_vehicle(result: Any) -> dict[str, Any] | None:
    """Highest-confidence YOLO vehicle from the evidence the V6 run collected."""
    # ponytail: "considered" = top-confidence vehicle; switch to the pipeline's own
    # pick if V6 ever selects a single reference object for depth.
    evidence = getattr(result, "evidence", None)
    rows = (getattr(evidence, "features", None) or {}).get("reference_object_diagnostics") or []
    vehicles = [row for row in rows if isinstance(row, dict) and row.get("label") in VEHICLE_LABELS
                and isinstance(row.get("bbox"), (list, tuple)) and len(row["bbox"]) == 4]
    if not vehicles:
        return None
    best = max(vehicles, key=lambda row: row.get("detector_confidence") or 0.0)
    return {"label": best["label"], "detector_confidence": best.get("detector_confidence"),
            "bbox": [int(v) for v in best["bbox"]],
            "water_submersion_ratio": best.get("water_submersion_ratio")}


def _font(size: int):
    try:
        return ImageFont.load_default(size=size)
    except TypeError:  # Pillow < 10.1 has no sized default font
        return ImageFont.load_default()


def _label(draw: ImageDraw.ImageDraw, xy: tuple[int, int], text: str, color, font) -> None:
    """Text on a solid colored tag; drawn above xy (below it at the top edge), kept inside the image."""
    left, top, right, bottom = draw.textbbox((0, 0), text, font=font)
    pad = max(4, (bottom - top) // 4)
    width, height = right - left + 2 * pad, bottom - top + 2 * pad
    x = max(0, min(xy[0], draw.im.size[0] - width))
    y = xy[1] - height if xy[1] - height >= 0 else xy[1]
    draw.rectangle((x, y, x + width, y + height), fill=color)
    draw.text((x + pad - left, y + pad - top), text, fill=WHITE, font=font)


def annotate(image_rgb: np.ndarray, vehicle: dict[str, Any] | None,
             depth_cm: float | None = None, show_depth: bool = False) -> Image.Image:
    """Green box = considered vehicle, optional depth banner."""
    image = Image.fromarray(np.asarray(image_rgb, dtype=np.uint8)).convert("RGB")
    draw = ImageDraw.Draw(image)
    side = min(image.size)
    width = max(3, round(side / 150))
    font = _font(max(20, round(side / 11)))
    if vehicle:
        x1, y1, x2, y2 = vehicle["bbox"]
        draw.rectangle((x1, y1, x2, y2), outline=GREEN, width=width)
        _label(draw, (x1, y1), f"{vehicle['label']} {float(vehicle.get('detector_confidence') or 0):.2f}", GREEN, font)
    if show_depth:
        text = f"Depth: {depth_cm:.1f} cm" if isinstance(depth_cm, (int, float)) else "Depth: N/A"
        _label(draw, (width, width), text, (16, 61, 103), _font(max(26, round(side / 8))))
    return image


def to_jpeg(image: Image.Image) -> bytes:
    output = BytesIO()
    image.save(output, format="JPEG", quality=88)
    return output.getvalue()


if __name__ == "__main__":
    from types import SimpleNamespace
    rows = [{"label": "person", "detector_confidence": 0.99, "bbox": [0, 0, 5, 5]},
            {"label": "car", "detector_confidence": 0.6, "bbox": [2, 2, 20, 20]},
            {"label": "truck", "detector_confidence": 0.8, "bbox": [140, 60, 199, 120]}]
    fake = SimpleNamespace(evidence=SimpleNamespace(features={"reference_object_diagnostics": rows}))
    pick = considered_vehicle(fake)
    assert pick["label"] == "truck" and pick["bbox"] == [140, 60, 199, 120], pick
    assert considered_vehicle(SimpleNamespace(evidence=None)) is None
    pixels = np.asarray(Image.open(BytesIO(to_jpeg(annotate(np.zeros((200, 200, 3), np.uint8), pick, 12.3, True)))))
    assert pixels[90, 141, 1] > 150  # green vehicle edge
    assert pixels[45:58, 199 - 5, 1].max() > 150  # label tag reaches the right edge instead of being cut off
    print("v6_annotation ok")
