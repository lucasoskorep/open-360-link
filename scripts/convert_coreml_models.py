#!/usr/bin/env python3
"""Download, convert, compile, verify, and benchmark CoreML models for Open 360 Link.

Models produced (FP16 MLProgram, minimum_deployment_target=macOS13):
  1. RVM_MobileNetV3_960x540.mlmodelc     (RobustVideoMatting MobileNetV3, downsample_ratio=0.5)
  2. RVM_MobileNetV3_512x288.mlmodelc     (RobustVideoMatting MobileNetV3, downsample_ratio=0.5)
  3. DepthAnythingV2_Small_392x224.mlmodelc (depth-anything/Depth-Anything-V2-Small-hf)
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import shutil
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

import coremltools as ct
import numpy as np

RVM_TAG = "v1.0.0"
RVM_WEIGHTS_URL = (
    f"https://github.com/PeterL1n/RobustVideoMatting/releases/download/{RVM_TAG}/rvm_mobilenetv3.pth"
)
RVM_MODEL_FILES = [
    "__init__.py",
    "decoder.py",
    "deep_guided_filter.py",
    "fast_guided_filter.py",
    "lraspp.py",
    "mobilenetv3.py",
    "model.py",
    "resnet.py",
]
RVM_RAW_BASE = f"https://raw.githubusercontent.com/PeterL1n/RobustVideoMatting/{RVM_TAG}/model"
DAV2_REPO_ID = "depth-anything/Depth-Anything-V2-Small-hf"
DAV2_MEAN = [0.485, 0.456, 0.406]
DAV2_STD = [0.229, 0.224, 0.225]

MANIFEST_FILENAME = "models-manifest.json"

MODEL_SPECS: list[dict[str, Any]] = [
    {
        "name": "RVM_MobileNetV3_960x540",
        "kind": "rvm",
        "width": 960,
        "height": 540,
        "downsample_ratio": 0.5,
        "description": "RobustVideoMatting MobileNetV3 (960x540, downsample_ratio=0.5) for primary matting.",
        "source_repo": "PeterL1n/RobustVideoMatting",
        "source_ref": RVM_TAG,
        "license": "GPL-3.0",
    },
    {
        "name": "RVM_MobileNetV3_512x288",
        "kind": "rvm",
        "width": 512,
        "height": 288,
        "downsample_ratio": 0.5,
        "description": "RobustVideoMatting MobileNetV3 (512x288, downsample_ratio=0.5) for 60fps low-power mode.",
        "source_repo": "PeterL1n/RobustVideoMatting",
        "source_ref": RVM_TAG,
        "license": "GPL-3.0",
    },
    {
        "name": "DepthAnythingV2_Small_392x224",
        "kind": "depth_anything_v2",
        "width": 392,
        "height": 224,
        "description": "Depth Anything V2 Small (392x224) monocular relative inverse depth for bokeh.",
        "source_repo": DAV2_REPO_ID,
        "source_ref": "main",
        "license": "Apache-2.0",
    },
]


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def sha256_tree(root: Path) -> str:
    h = hashlib.sha256()
    files = sorted(p for p in root.rglob("*") if p.is_file())
    for p in files:
        rel = p.relative_to(root).as_posix().encode("utf-8")
        h.update(rel)
        h.update(b"\0")
        with p.open("rb") as f:
            for chunk in iter(lambda: f.read(1024 * 1024), b""):
                h.update(chunk)
        h.update(b"\0")
    return h.hexdigest()


def dir_size_bytes(root: Path) -> int:
    return sum(p.stat().st_size for p in root.rglob("*") if p.is_file())


def ensure_ssd_cache_mounted(cache_dir: Path) -> None:
    if str(cache_dir).startswith("/Volumes/1TB SSD"):
        mount_out = subprocess.check_output(["mount"], text=True)
        if "/Volumes/1TB SSD" not in mount_out:
            raise RuntimeError(
                "/Volumes/1TB SSD is not mounted! Refusing to write caches to Macintosh HD."
            )
    for sub in ("uv-cache", "hf-home", "torch-home", "tmp", "mlpackages", "weights", "rvm_repo"):
        (cache_dir / sub).mkdir(parents=True, exist_ok=True)
    os.environ["UV_CACHE_DIR"] = str(cache_dir / "uv-cache")
    os.environ["HF_HOME"] = str(cache_dir / "hf-home")
    os.environ["TORCH_HOME"] = str(cache_dir / "torch-home")
    os.environ["TMPDIR"] = str(cache_dir / "tmp")


def download_file(url: str, dst: Path) -> None:
    import requests

    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp = dst.with_suffix(dst.suffix + ".part")
    print(f"    downloading {url} -> {dst.name}")
    with requests.get(url, stream=True, timeout=120) as resp:
        resp.raise_for_status()
        with tmp.open("wb") as f:
            for chunk in resp.iter_content(chunk_size=1024 * 256):
                if chunk:
                    f.write(chunk)
    tmp.replace(dst)


def ensure_rvm_assets(cache_dir: Path) -> tuple[Path, Path]:
    import requests

    rvm_pkg_dir = cache_dir / "rvm_repo" / "model"
    rvm_pkg_dir.mkdir(parents=True, exist_ok=True)
    for fname in RVM_MODEL_FILES:
        dst = rvm_pkg_dir / fname
        if not dst.exists() or dst.stat().st_size == 0:
            url = f"{RVM_RAW_BASE}/{fname}"
            resp = requests.get(url, timeout=60)
            resp.raise_for_status()
            dst.write_bytes(resp.content)

    weights_path = cache_dir / "weights" / "rvm_mobilenetv3.pth"
    if not weights_path.exists() or weights_path.stat().st_size == 0:
        download_file(RVM_WEIGHTS_URL, weights_path)
    return cache_dir / "rvm_repo", weights_path


def make_synthetic_frame(height: int, width: int, frame_idx: int) -> np.ndarray:
    """Deterministic RGB float32 [1, 3, H, W] frame in [0, 1] with a moving foreground disk."""
    yy, xx = np.mgrid[0:height, 0:width].astype(np.float32)
    xn = xx / max(width - 1, 1)
    yn = yy / max(height - 1, 1)

    bg_r = 0.15 + 0.35 * xn
    bg_g = 0.20 + 0.30 * yn
    bg_b = 0.25 + 0.35 * (1.0 - xn)

    cx = 0.45 + 0.05 * frame_idx
    cy = 0.52 - 0.02 * frame_idx
    dist = ((xn - cx) / 0.18) ** 2 + ((yn - cy) / 0.34) ** 2
    mask = (dist < 1.0).astype(np.float32)

    fg_r = 0.85 * mask
    fg_g = (0.68 - 0.15 * yn) * mask
    fg_b = (0.58 - 0.10 * xn) * mask

    rgb = np.stack(
        [
            bg_r * (1.0 - mask) + fg_r,
            bg_g * (1.0 - mask) + fg_g,
            bg_b * (1.0 - mask) + fg_b,
        ],
        axis=0,
    )
    return np.clip(rgb, 0.0, 1.0)[None, ...].astype(np.float32)


def extract_dtype_name(proto_tensor_type: Any) -> str:
    # coremltools FeatureTypes_pb2.ArrayFeatureType.ArrayDataType enum values
    mapping = {
        65552: "float16",
        65568: "float32",
        65600: "float64",
        131104: "int32",
    }
    return mapping.get(proto_tensor_type, f"enum_{proto_tensor_type}")


def describe_mlmodel_io(mlmodel: ct.models.MLModel) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    spec = mlmodel.get_spec()
    inputs = []
    for feat in spec.description.input:
        mt = feat.type.multiArrayType
        inputs.append(
            {
                "name": feat.name,
                "shape": [int(d) for d in mt.shape],
                "dtype": extract_dtype_name(mt.dataType),
            }
        )
    outputs = []
    for feat in spec.description.output:
        mt = feat.type.multiArrayType
        outputs.append(
            {
                "name": feat.name,
                "shape": [int(d) for d in mt.shape],
                "dtype": extract_dtype_name(mt.dataType),
            }
        )
    return inputs, outputs


def compile_mlpackage(mlpackage_path: Path, models_dir: Path) -> Path:
    target_mlmodelc = models_dir / f"{mlpackage_path.stem}.mlmodelc"
    if target_mlmodelc.exists():
        shutil.rmtree(target_mlmodelc)
    cmd = ["xcrun", "coremlcompiler", "compile", str(mlpackage_path), str(models_dir)]
    print(f"    compiling: {' '.join(cmd)}")
    subprocess.run(cmd, check=True)
    if not target_mlmodelc.exists():
        raise RuntimeError(f"Expected compiled bundle at {target_mlmodelc}, but it was not created.")
    return target_mlmodelc


def convert_rvm_model(
    spec_cfg: dict[str, Any],
    cache_dir: Path,
    models_dir: Path,
    force: bool,
) -> dict[str, Any]:
    import torch
    from torch import nn
    from torch.nn import functional as F

    name = spec_cfg["name"]
    width = spec_cfg["width"]
    height = spec_cfg["height"]
    downsample_ratio = float(spec_cfg["downsample_ratio"])

    mlpackage_path = cache_dir / "mlpackages" / f"{name}.mlpackage"
    mlmodelc_path = models_dir / f"{name}.mlmodelc"
    rvm_repo_dir, weights_path = ensure_rvm_assets(cache_dir)
    weights_sha256 = sha256_file(weights_path)

    if str(rvm_repo_dir) not in sys.path:
        sys.path.insert(0, str(rvm_repo_dir))
    # RVM v1.0.0 imports torchvision.models.utils.load_state_dict_from_url, moved to torch.hub in newer torchvision.
    if "torchvision.models.utils" not in sys.modules:
        import types

        utils_shim = types.ModuleType("torchvision.models.utils")
        utils_shim.load_state_dict_from_url = torch.hub.load_state_dict_from_url
        sys.modules["torchvision.models.utils"] = utils_shim
    from model.model import MattingNetwork

    print(f"==> Building {name} ({width}x{height}, downsample_ratio={downsample_ratio})...")
    base_model = MattingNetwork("mobilenetv3")
    state_dict = torch.load(str(weights_path), map_location="cpu", weights_only=True)
    base_model.load_state_dict(state_dict)
    base_model.eval()

    class RVMAlphaOnlyWrapper(nn.Module):
        def __init__(self, net: nn.Module, ratio: float):
            super().__init__()
            self.net = net
            self.ratio = float(ratio)

        def forward(
            self,
            src: torch.Tensor,
            r1i: torch.Tensor,
            r2i: torch.Tensor,
            r3i: torch.Tensor,
            r4i: torch.Tensor,
        ):
            src_sm = F.interpolate(
                src,
                scale_factor=self.ratio,
                mode="bilinear",
                align_corners=False,
                recompute_scale_factor=False,
            )
            f1, f2, f3, f4 = self.net.backbone(src_sm)
            f4 = self.net.aspp(f4)
            hid, r1o, r2o, r3o, r4o = self.net.decoder(
                src_sm, f1, f2, f3, f4, r1i, r2i, r3i, r4i
            )
            fgr_res, base_pha = self.net.project_mat(hid).split([3, 1], dim=1)
            ref = self.net.refiner
            base_x = torch.cat([src_sm, src_sm.mean(1, keepdim=True)], dim=1)
            base_y = torch.cat([fgr_res, base_pha], dim=1)
            mean_x = ref.box_filter(base_x)
            mean_y = ref.box_filter(base_y)
            cov_xy = ref.box_filter(base_x * base_y) - mean_x * mean_y
            var_x = ref.box_filter(base_x * base_x) - mean_x * mean_x
            A = ref.conv(torch.cat([cov_xy, var_x, hid], dim=1))
            b = mean_y - A * mean_x
            H, W = src.shape[2], src.shape[3]
            A_pha = F.interpolate(A[:, 3:4], (H, W), mode="bilinear", align_corners=False)
            b_pha = F.interpolate(b[:, 3:4], (H, W), mode="bilinear", align_corners=False)
            fine_luma = src.mean(1, keepdim=True)
            pha = (A_pha * fine_luma + b_pha).clamp(0.0, 1.0)
            return pha, r1o, r2o, r3o, r4o

    # Discover exact recurrent state shapes via initial dummy pass with None states.
    with torch.no_grad():
        dummy_src = torch.zeros(1, 3, height, width, dtype=torch.float32)
        fgr0, pha0, r1_0, r2_0, r3_0, r4_0 = base_model(
            dummy_src, None, None, None, None, downsample_ratio=downsample_ratio
        )
        r_shapes = [tuple(int(d) for d in t.shape) for t in (r1_0, r2_0, r3_0, r4_0)]
        print(f"    discovered recurrent shapes: r1={r_shapes[0]} r2={r_shapes[1]} r3={r_shapes[2]} r4={r_shapes[3]}")

        # Verify recurrent pass keeps shapes identical and alpha-only refiner matches original.
        r_zeros = [torch.zeros(s, dtype=torch.float32) for s in r_shapes]
        wrapper = RVMAlphaOnlyWrapper(base_model, downsample_ratio).eval()
        pha1, r1_1, r2_1, r3_1, r4_1 = wrapper(dummy_src, *r_zeros)
        out_r_shapes = [tuple(int(d) for d in t.shape) for t in (r1_1, r2_1, r3_1, r4_1)]
        if out_r_shapes != r_shapes:
            raise RuntimeError(
                f"Recurrent shape mismatch for {name}: in={r_shapes}, out={out_r_shapes}"
            )
        assert tuple(pha1.shape) == (1, 1, height, width), f"Unexpected pha shape: {pha1.shape}"

        # Reference output on synthetic frame 0 for parity check against CoreML FP16.
        ref_frame = torch.from_numpy(make_synthetic_frame(height, width, 0))
        ref_fgr, ref_pha, *_ = base_model(ref_frame, *r_zeros, downsample_ratio=downsample_ratio)
        alpha_only_pha, *_ = wrapper(ref_frame, *r_zeros)
        max_alpha_diff = float((ref_pha - alpha_only_pha).abs().max())
        if max_alpha_diff >= 1e-6:
            raise RuntimeError(f"Alpha-only wrapper diverged from base model: max_diff={max_alpha_diff}")
        print(f"    verified PyTorch alpha-only parity: max_diff={max_alpha_diff:.8f}")
        ref_fgr_np = ref_fgr.numpy()
        ref_pha_np = ref_pha.numpy()

    if force or not mlmodelc_path.exists():
        if mlpackage_path.exists():
            shutil.rmtree(mlpackage_path)

        print(f"    tracing PyTorch model for {name}...")
        traced = torch.jit.trace(wrapper, (dummy_src, *r_zeros), strict=False)
        traced.eval()

        print(f"    converting {name} to CoreML FP16 I/O alpha-only MLProgram (macOS13+)...")
        mlmodel = ct.convert(
            traced,
            convert_to="mlprogram",
            compute_precision=ct.precision.FLOAT16,
            minimum_deployment_target=ct.target.macOS13,
            inputs=[
                ct.TensorType(name="src", shape=(1, 3, height, width), dtype=np.float16),
                ct.TensorType(name="r1i", shape=r_shapes[0], dtype=np.float16),
                ct.TensorType(name="r2i", shape=r_shapes[1], dtype=np.float16),
                ct.TensorType(name="r3i", shape=r_shapes[2], dtype=np.float16),
                ct.TensorType(name="r4i", shape=r_shapes[3], dtype=np.float16),
            ],
            outputs=[
                ct.TensorType(name="pha", dtype=np.float16),
                ct.TensorType(name="r1o", dtype=np.float16),
                ct.TensorType(name="r2o", dtype=np.float16),
                ct.TensorType(name="r3o", dtype=np.float16),
                ct.TensorType(name="r4o", dtype=np.float16),
            ],
        )
        mlmodel.short_description = spec_cfg["description"]
        mlmodel.license = spec_cfg["license"]
        mlmodel.save(str(mlpackage_path))
        inputs_meta, outputs_meta = describe_mlmodel_io(mlmodel)
        mlmodelc_path = compile_mlpackage(mlpackage_path, models_dir)
    else:
        print(f"    reusing existing compiled bundle {mlmodelc_path} (use --force to rebuild)")
        inputs_meta, outputs_meta = read_compiled_metadata_io(mlmodelc_path)

    # Enrich metadata with semantic ranges/normalization.
    for inp in inputs_meta:
        if inp["name"] == "src":
            inp["color_order"] = "RGB"
            inp["layout"] = "NCHW"
            inp["value_range"] = [0.0, 1.0]
            inp["normalization"] = (
                "Applied inside MobileNetV3 encoder: (x - [0.485, 0.456, 0.406]) / "
                "[0.229, 0.224, 0.225]. Pass linear RGB [0, 1] float16 NCHW."
            )
        else:
            inp["layout"] = "NCHW"
            inp["value_range"] = "unbounded finite float16 (zeros on first frame)"
            inp["normalization"] = "feed previous frame's matching r*o output tensor"
    for out in outputs_meta:
        if out["name"] == "fgr":
            out["color_order"] = "RGB"
            out["layout"] = "NCHW"
            out["value_range"] = [0.0, 1.0]
            out["notes"] = "Predicted foreground RGB clamped to [0, 1]"
        elif out["name"] == "pha":
            out["layout"] = "NCHW"
            out["value_range"] = [0.0, 1.0]
            out["notes"] = "Predicted alpha matte clamped to [0, 1] float16 (1=foreground, 0=background)"
        else:
            out["layout"] = "NCHW"
            out["value_range"] = "unbounded finite float16"
            out["notes"] = "Recurrent ConvGRU state; pass to matching r*i on next frame"

    verify_info = verify_and_benchmark_rvm(
        mlmodelc_path=mlmodelc_path,
        height=height,
        width=width,
        r_shapes=r_shapes,
        warmup=5,
        iters=30,
        ref_fgr=ref_fgr_np,
        ref_pha=ref_pha_np,
    )

    return {
        "name": name,
        "kind": "rvm",
        "filename": mlmodelc_path.name,
        "format": "MLProgram (compiled .mlmodelc)",
        "compute_precision": "FLOAT16",
        "minimum_deployment_target": "macOS13",
        "downsample_ratio": downsample_ratio,
        "source_repo": spec_cfg["source_repo"],
        "source_ref": spec_cfg["source_ref"],
        "source_weights_url": RVM_WEIGHTS_URL,
        "source_weights_sha256": weights_sha256,
        "license": spec_cfg["license"],
        "bundle_sha256": sha256_tree(mlmodelc_path),
        "bundle_size_bytes": dir_size_bytes(mlmodelc_path),
        "bundle_size_mb": round(dir_size_bytes(mlmodelc_path) / (1024 * 1024), 3),
        "inputs": inputs_meta,
        "outputs": outputs_meta,
        "verification": verify_info["verification"],
        "latency_ms": verify_info["latency_ms"],
        "pytorch_fp32_parity": verify_info["parity"],
    }


def convert_dav2_model(
    spec_cfg: dict[str, Any],
    cache_dir: Path,
    models_dir: Path,
    force: bool,
) -> dict[str, Any]:
    import torch
    from torch import nn
    from torch.nn import functional as F
    from huggingface_hub import hf_hub_download
    from transformers import AutoModelForDepthEstimation

    name = spec_cfg["name"]
    width = spec_cfg["width"]
    height = spec_cfg["height"]

    mlpackage_path = cache_dir / "mlpackages" / f"{name}.mlpackage"
    mlmodelc_path = models_dir / f"{name}.mlmodelc"

    print(f"==> Building {name} ({width}x{height})...")
    safetensors_path = Path(
        hf_hub_download(
            repo_id=DAV2_REPO_ID,
            filename="model.safetensors",
            cache_dir=str(cache_dir / "hf-home" / "hub"),
        )
    )
    weights_sha256 = sha256_file(safetensors_path)

    base_model = AutoModelForDepthEstimation.from_pretrained(
        DAV2_REPO_ID,
        cache_dir=str(cache_dir / "hf-home" / "hub"),
        attn_implementation="eager",
    )
    base_model.eval()

    # Pre-interpolate DINOv2 position embeddings for static (height, width) once in PyTorch FP32.
    # Dinov2Embeddings.interpolate_pos_encoding otherwise emits upsample_bicubic2d whenever
    # torch.jit.is_tracing() is True, which coremltools 9.0 does not implement.
    import types

    dinov2_emb = base_model.backbone.embeddings
    with torch.no_grad():
        dummy_norm = torch.zeros(1, 3, height, width, dtype=torch.float32)
        patch_emb = dinov2_emb.patch_embeddings(dummy_norm)
        cls_tok = dinov2_emb.cls_token.expand(1, -1, -1)
        full_emb = torch.cat((cls_tok, patch_emb), dim=1)
        static_pos = dinov2_emb.interpolate_pos_encoding(full_emb, height, width).detach().clone()
    dinov2_emb.position_embeddings = nn.Parameter(static_pos, requires_grad=False)

    def _static_pos_encoding(self_emb: Any, _embeddings: torch.Tensor, _h: int, _w: int) -> torch.Tensor:
        return self_emb.position_embeddings

    dinov2_emb.interpolate_pos_encoding = types.MethodType(_static_pos_encoding, dinov2_emb)

    class DepthAnythingV2Wrapper(nn.Module):
        def __init__(self, net: nn.Module):
            super().__init__()
            self.net = net
            self.register_buffer(
                "mean",
                torch.tensor(DAV2_MEAN, dtype=torch.float32).view(1, 3, 1, 1),
            )
            self.register_buffer(
                "std",
                torch.tensor(DAV2_STD, dtype=torch.float32).view(1, 3, 1, 1),
            )

        def forward(self, image: torch.Tensor) -> torch.Tensor:
            x = (image - self.mean) / self.std
            out = self.net(pixel_values=x).predicted_depth
            if out.ndim == 3:
                out = out.unsqueeze(1)
            return out

    wrapper = DepthAnythingV2Wrapper(base_model).eval()

    with torch.no_grad():
        ref_frame_np = make_synthetic_frame(height, width, 0)
        ref_frame = torch.from_numpy(ref_frame_np)
        ref_depth = wrapper(ref_frame)
        if tuple(ref_depth.shape) != (1, 1, height, width):
            raise RuntimeError(
                f"Expected DepthAnythingV2 output shape (1, 1, {height}, {width}), got {tuple(ref_depth.shape)}"
            )
        ref_depth_np = ref_depth.numpy()

    if force or not mlmodelc_path.exists():
        if mlpackage_path.exists():
            shutil.rmtree(mlpackage_path)

        print(f"    tracing PyTorch model for {name}...")
        dummy_img = torch.zeros(1, 3, height, width, dtype=torch.float32)
        traced = torch.jit.trace(wrapper, (dummy_img,), strict=False)
        traced.eval()

        print(f"    converting {name} to CoreML FP16 I/O MLProgram (macOS13+)...")
        mlmodel = ct.convert(
            traced,
            convert_to="mlprogram",
            compute_precision=ct.precision.FLOAT16,
            minimum_deployment_target=ct.target.macOS13,
            inputs=[
                ct.TensorType(name="image", shape=(1, 3, height, width), dtype=np.float16),
            ],
            outputs=[
                ct.TensorType(name="depth", dtype=np.float16),
            ],
        )
        mlmodel.short_description = spec_cfg["description"]
        mlmodel.license = spec_cfg["license"]
        mlmodel.save(str(mlpackage_path))
        inputs_meta, outputs_meta = describe_mlmodel_io(mlmodel)
        mlmodelc_path = compile_mlpackage(mlpackage_path, models_dir)
    else:
        print(f"    reusing existing compiled bundle {mlmodelc_path} (use --force to rebuild)")
        inputs_meta, outputs_meta = read_compiled_metadata_io(mlmodelc_path)

    for inp in inputs_meta:
        inp["color_order"] = "RGB"
        inp["layout"] = "NCHW"
        inp["value_range"] = [0.0, 1.0]
        inp["normalization"] = (
            f"Applied inside model: (x - {DAV2_MEAN}) / {DAV2_STD}. Pass linear RGB [0, 1] float16."
        )
    for out in outputs_meta:
        out["layout"] = "NCHW"
        out["value_range"] = "raw non-negative relative inverse depth (float, higher = closer)"
        out["normalization"] = (
            "raw_relative_inverse_depth (no per-frame min-max baked in, preserving cross-frame stability for temporal smoothing/bokeh)"
        )

    verify_info = verify_and_benchmark_dav2(
        mlmodelc_path=mlmodelc_path,
        height=height,
        width=width,
        warmup=5,
        iters=30,
        ref_depth=ref_depth_np,
    )

    return {
        "name": name,
        "kind": "depth_anything_v2",
        "filename": mlmodelc_path.name,
        "format": "MLProgram (compiled .mlmodelc)",
        "compute_precision": "FLOAT16",
        "minimum_deployment_target": "macOS13",
        "source_repo": DAV2_REPO_ID,
        "source_ref": "main",
        "source_weights_sha256": weights_sha256,
        "license": spec_cfg["license"],
        "bundle_sha256": sha256_tree(mlmodelc_path),
        "bundle_size_bytes": dir_size_bytes(mlmodelc_path),
        "bundle_size_mb": round(dir_size_bytes(mlmodelc_path) / (1024 * 1024), 3),
        "inputs": inputs_meta,
        "outputs": outputs_meta,
        "verification": verify_info["verification"],
        "latency_ms": verify_info["latency_ms"],
        "pytorch_fp32_parity": verify_info["parity"],
    }


def parse_metadata_shape(shape_str: str) -> list[int]:
    cleaned = shape_str.strip().strip("[]()")
    if not cleaned:
        return []
    return [int(x.strip()) for x in cleaned.split(",") if x.strip()]


def read_compiled_metadata_io(mlmodelc_path: Path) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    meta_path = mlmodelc_path / "metadata.json"
    if not meta_path.exists():
        return [], []
    data = json.loads(meta_path.read_text(encoding="utf-8"))
    if isinstance(data, list) and data:
        data = data[0]

    def convert_list(items: list[dict[str, Any]]) -> list[dict[str, Any]]:
        out = []
        for item in items:
            dtype = item.get("dataType", "unknown").lower()
            if dtype == "float32" or dtype == "fp32":
                dtype = "float32"
            elif dtype == "float16" or dtype == "fp16":
                dtype = "float16"
            out.append(
                {
                    "name": item["name"],
                    "shape": parse_metadata_shape(str(item.get("shape", ""))),
                    "dtype": dtype,
                }
            )
        return out

    return convert_list(data.get("inputSchema", [])), convert_list(data.get("outputSchema", []))


def compute_latency_stats(
    warmup_first_ms: float, samples_ms: list[float], compute_units: str = "ALL"
) -> dict[str, Any]:
    arr = np.asarray(samples_ms, dtype=np.float64)
    return {
        "warmup_first_ms": round(float(warmup_first_ms), 3),
        "median_ms": round(float(np.median(arr)), 3),
        "p95_ms": round(float(np.percentile(arr, 95)), 3),
        "mean_ms": round(float(np.mean(arr)), 3),
        "min_ms": round(float(np.min(arr)), 3),
        "max_ms": round(float(np.max(arr)), 3),
        "iters": int(len(samples_ms)),
        "compute_units": compute_units,
    }


def verify_and_benchmark_rvm(
    mlmodelc_path: Path,
    height: int,
    width: int,
    r_shapes: list[tuple[int, ...]] | None,
    warmup: int = 5,
    iters: int = 30,
    ref_fgr: np.ndarray | None = None,
    ref_pha: np.ndarray | None = None,
) -> dict[str, Any]:
    inputs_meta, outputs_meta = read_compiled_metadata_io(mlmodelc_path)
    in_by_name = {x["name"]: x for x in inputs_meta}
    out_names = {x["name"] for x in outputs_meta}
    if r_shapes is None:
        r_shapes = [tuple(in_by_name[f"r{i}i"]["shape"]) for i in (1, 2, 3, 4)]

    src_dtype_str = in_by_name.get("src", {}).get("dtype", "float32")
    in_dtype = np.float16 if src_dtype_str == "float16" else np.float32
    has_fgr = "fgr" in out_names

    print(f"    verifying {mlmodelc_path.name} with ct.ComputeUnit.CPU_AND_GPU (dtype={src_dtype_str}, fgr={has_fgr})...")
    t_load0 = time.perf_counter()
    model = ct.models.CompiledMLModel(str(mlmodelc_path), compute_units=ct.ComputeUnit.CPU_AND_GPU)
    load_ms = (time.perf_counter() - t_load0) * 1000.0

    # 3 sequential frames passing r1o..r4o -> r1i..r4i
    r_state = [np.zeros(s, dtype=in_dtype) for s in r_shapes]
    frame_stats = []
    first_frame_out = None
    first_call_ms = 0.0
    prev_pha = None

    for idx in range(3):
        src = make_synthetic_frame(height, width, idx).astype(in_dtype, copy=False)
        feed = {
            "src": src,
            "r1i": r_state[0],
            "r2i": r_state[1],
            "r3i": r_state[2],
            "r4i": r_state[3],
        }
        t0 = time.perf_counter()
        out = model.predict(feed)
        dt_ms = (time.perf_counter() - t0) * 1000.0
        if idx == 0:
            first_call_ms = dt_ms
            first_frame_out = out

        expected_keys = {"pha", "r1o", "r2o", "r3o", "r4o"}
        if has_fgr:
            expected_keys.add("fgr")
        missing = expected_keys - set(out.keys())
        if missing:
            raise RuntimeError(f"{mlmodelc_path.name} missing outputs: {sorted(missing)}")

        pha = np.asarray(out["pha"], dtype=np.float32)
        next_r = [np.asarray(out[f"r{i}o"]) for i in (1, 2, 3, 4)]

        if has_fgr:
            fgr = np.asarray(out["fgr"], dtype=np.float32)
            if fgr.shape != (1, 3, height, width):
                raise RuntimeError(f"Bad fgr shape: {fgr.shape}")
            if not np.all(np.isfinite(fgr)):
                raise RuntimeError(f"Non-finite values in fgr on frame {idx}")
            fgr_min, fgr_max = float(fgr.min()), float(fgr.max())
            if fgr_min < -1e-3 or fgr_max > 1.0 + 1e-3:
                raise RuntimeError(
                    f"{mlmodelc_path.name} fgr out of [0,1] bounds on frame {idx}: [{fgr_min}, {fgr_max}]"
                )
        else:
            fgr_min, fgr_max = None, None

        if pha.shape != (1, 1, height, width):
            raise RuntimeError(f"Bad pha shape: {pha.shape}")
        for i, (arr, exp_shape) in enumerate(zip(next_r, r_shapes), start=1):
            if arr.shape != exp_shape:
                raise RuntimeError(f"Bad r{i}o shape: {arr.shape}, expected {exp_shape}")
            if not np.all(np.isfinite(arr)):
                raise RuntimeError(f"Non-finite values in r{i}o on frame {idx}")

        if not np.all(np.isfinite(pha)):
            raise RuntimeError(f"Non-finite values in pha on frame {idx}")

        pha_min, pha_max = float(pha.min()), float(pha.max())
        if pha_min < -1e-3 or pha_max > 1.0 + 1e-3:
            raise RuntimeError(
                f"{mlmodelc_path.name} pha out of [0,1] bounds on frame {idx}: [{pha_min}, {pha_max}]"
            )

        r_norms = [round(float(np.linalg.norm(arr.astype(np.float32))), 4) for arr in next_r]
        if all(n == 0.0 for n in r_norms):
            raise RuntimeError(f"{mlmodelc_path.name} recurrent states stayed all zero on frame {idx}")

        pha_delta = float(np.mean(np.abs(pha - prev_pha))) if prev_pha is not None else None
        prev_pha = pha.copy()
        r_state = [arr.astype(in_dtype, copy=False) for arr in next_r]
        entry_stat: dict[str, Any] = {
            "frame": idx,
            "pha_min": round(pha_min, 5),
            "pha_max": round(pha_max, 5),
            "pha_mean": round(float(pha.mean()), 5),
            "r_norms": r_norms,
            "pha_mean_abs_delta_from_prev": round(pha_delta, 6) if pha_delta is not None else None,
        }
        if fgr_min is not None and fgr_max is not None:
            entry_stat["fgr_min"] = round(fgr_min, 5)
            entry_stat["fgr_max"] = round(fgr_max, 5)
        frame_stats.append(entry_stat)

    parity = None
    if ref_pha is not None and first_frame_out is not None:
        cm_pha = np.asarray(first_frame_out["pha"], dtype=np.float32)
        parity = {
            "pha_mae": round(float(np.mean(np.abs(cm_pha - ref_pha))), 6),
            "pha_max_abs_diff": round(float(np.max(np.abs(cm_pha - ref_pha))), 6),
        }
        if has_fgr and ref_fgr is not None:
            cm_fgr = np.asarray(first_frame_out["fgr"], dtype=np.float32)
            parity["fgr_mae"] = round(float(np.mean(np.abs(cm_fgr - ref_fgr))), 6)
            parity["fgr_max_abs_diff"] = round(float(np.max(np.abs(cm_fgr - ref_fgr))), 6)

    # Additional warmup + steady-state timing loop passing recurrent state.
    bench_src = make_synthetic_frame(height, width, 1).astype(in_dtype, copy=False)
    bench_r = [np.zeros(s, dtype=in_dtype) for s in r_shapes]
    for _ in range(max(warmup - 3, 2)):
        out = model.predict(
            {
                "src": bench_src,
                "r1i": bench_r[0],
                "r2i": bench_r[1],
                "r3i": bench_r[2],
                "r4i": bench_r[3],
            }
        )
        bench_r = [np.asarray(out[f"r{i}o"]).astype(in_dtype, copy=False) for i in (1, 2, 3, 4)]

    samples_ms: list[float] = []
    for _ in range(iters):
        feed = {
            "src": bench_src,
            "r1i": bench_r[0],
            "r2i": bench_r[1],
            "r3i": bench_r[2],
            "r4i": bench_r[3],
        }
        t0 = time.perf_counter()
        out = model.predict(feed)
        samples_ms.append((time.perf_counter() - t0) * 1000.0)
        bench_r = [np.asarray(out[f"r{i}o"]).astype(in_dtype, copy=False) for i in (1, 2, 3, 4)]

    latency = compute_latency_stats(first_call_ms, samples_ms, compute_units="CPU_AND_GPU")
    latency["load_ms"] = round(load_ms, 3)

    print(
        f"    OK {mlmodelc_path.name}: load={latency['load_ms']}ms warmup={latency['warmup_first_ms']}ms "
        f"median={latency['median_ms']}ms p95={latency['p95_ms']}ms "
        f"pha=[{frame_stats[-1]['pha_min']}, {frame_stats[-1]['pha_max']}]"
    )
    if parity is not None:
        extra = f" fgr_mae={parity['fgr_mae']}" if "fgr_mae" in parity else ""
        print(
            f"       parity vs PyTorch FP32: pha_mae={parity['pha_mae']} "
            f"pha_max={parity['pha_max_abs_diff']}{extra}"
        )

    return {
        "verification": {
            "passed": True,
            "sequential_frames": 3,
            "all_finite": True,
            "alpha_in_unit_range": True,
            "frames": frame_stats,
        },
        "latency_ms": latency,
        "parity": parity,
    }


def verify_and_benchmark_dav2(
    mlmodelc_path: Path,
    height: int,
    width: int,
    warmup: int = 5,
    iters: int = 30,
    ref_depth: np.ndarray | None = None,
) -> dict[str, Any]:
    inputs_meta, _ = read_compiled_metadata_io(mlmodelc_path)
    img_dtype_str = next((x["dtype"] for x in inputs_meta if x["name"] == "image"), "float32")
    in_dtype = np.float16 if img_dtype_str == "float16" else np.float32

    print(f"    verifying {mlmodelc_path.name} with ct.ComputeUnit.CPU_AND_NE (dtype={img_dtype_str})...")
    t_load0 = time.perf_counter()
    model = ct.models.CompiledMLModel(str(mlmodelc_path), compute_units=ct.ComputeUnit.CPU_AND_NE)
    load_ms = (time.perf_counter() - t_load0) * 1000.0

    frame_stats = []
    first_depth = None
    first_call_ms = 0.0
    for idx in range(3):
        img = make_synthetic_frame(height, width, idx).astype(in_dtype, copy=False)
        t0 = time.perf_counter()
        out = model.predict({"image": img})
        dt_ms = (time.perf_counter() - t0) * 1000.0
        if idx == 0:
            first_call_ms = dt_ms
        if "depth" not in out:
            raise RuntimeError(f"{mlmodelc_path.name} missing output 'depth', got {list(out.keys())}")
        depth = np.asarray(out["depth"], dtype=np.float32)
        if depth.shape != (1, 1, height, width):
            raise RuntimeError(f"Bad depth shape: {depth.shape}, expected (1, 1, {height}, {width})")
        if not np.all(np.isfinite(depth)):
            raise RuntimeError(f"Non-finite values in depth on frame {idx}")
        if idx == 0:
            first_depth = depth
        d_std = float(depth.std())
        if d_std <= 0.0:
            raise RuntimeError(f"{mlmodelc_path.name} returned constant depth map on frame {idx}")
        frame_stats.append(
            {
                "frame": idx,
                "depth_min": round(float(depth.min()), 5),
                "depth_max": round(float(depth.max()), 5),
                "depth_mean": round(float(depth.mean()), 5),
                "depth_std": round(d_std, 5),
            }
        )

    parity = None
    if ref_depth is not None and first_depth is not None:
        mae = float(np.mean(np.abs(first_depth - ref_depth)))
        max_diff = float(np.max(np.abs(first_depth - ref_depth)))
        corr = float(np.corrcoef(first_depth.reshape(-1), ref_depth.reshape(-1))[0, 1])
        parity = {
            "depth_mae": round(mae, 6),
            "depth_max_abs_diff": round(max_diff, 6),
            "pearson_corr": round(corr, 6),
        }

    bench_img = make_synthetic_frame(height, width, 1).astype(in_dtype, copy=False)
    for _ in range(max(warmup - 3, 2)):
        model.predict({"image": bench_img})

    samples_ms: list[float] = []
    for _ in range(iters):
        t0 = time.perf_counter()
        model.predict({"image": bench_img})
        samples_ms.append((time.perf_counter() - t0) * 1000.0)

    latency = compute_latency_stats(first_call_ms, samples_ms, compute_units="CPU_AND_NE")
    latency["load_ms"] = round(load_ms, 3)

    print(
        f"    OK {mlmodelc_path.name}: load={latency['load_ms']}ms warmup={latency['warmup_first_ms']}ms "
        f"median={latency['median_ms']}ms p95={latency['p95_ms']}ms "
        f"depth=[{frame_stats[0]['depth_min']}, {frame_stats[0]['depth_max']}]"
    )
    if parity is not None:
        print(
            f"       parity vs PyTorch FP32: mae={parity['depth_mae']} "
            f"max={parity['depth_max_abs_diff']} corr={parity['pearson_corr']}"
        )

    return {
        "verification": {
            "passed": True,
            "sequential_frames": 3,
            "all_finite": True,
            "non_constant": True,
            "frames": frame_stats,
        },
        "latency_ms": latency,
        "parity": parity,
    }


def cleanup_mlpackages(cache_dir: Path) -> None:
    mlpkg_dir = cache_dir / "mlpackages"
    if mlpkg_dir.exists():
        for entry in mlpkg_dir.iterdir():
            if entry.suffix == ".mlpackage" and entry.is_dir():
                print(f"    cleaning intermediate {entry}")
                shutil.rmtree(entry)


def run_verify_only(models_dir: Path, warmup: int, iters: int) -> None:
    manifest_path = models_dir / MANIFEST_FILENAME
    if not manifest_path.exists():
        raise RuntimeError(f"Manifest not found at {manifest_path}. Run conversion first.")
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    models_by_name = {m["name"]: m for m in manifest.get("models", [])}

    print(f"==> Verifying compiled CoreML models in {models_dir} against {MANIFEST_FILENAME}...")
    for spec_cfg in MODEL_SPECS:
        name = spec_cfg["name"]
        entry = models_by_name.get(name)
        if entry is None:
            raise RuntimeError(f"Model {name} missing from {MANIFEST_FILENAME}")
        mlmodelc_path = models_dir / entry["filename"]
        if not mlmodelc_path.exists():
            raise RuntimeError(f"Compiled model missing: {mlmodelc_path}")

        actual_sha = sha256_tree(mlmodelc_path)
        expected_sha = entry.get("bundle_sha256")
        if expected_sha and actual_sha != expected_sha:
            raise RuntimeError(
                f"SHA-256 mismatch for {mlmodelc_path.name}: expected {expected_sha}, got {actual_sha}"
            )

        actual_inputs, actual_outputs = read_compiled_metadata_io(mlmodelc_path)
        exp_in_names = [x["name"] for x in entry["inputs"]]
        exp_out_names = [x["name"] for x in entry["outputs"]]
        if actual_inputs and [x["name"] for x in actual_inputs] != exp_in_names:
            raise RuntimeError(
                f"Input name mismatch for {name}: manifest={exp_in_names}, metadata={actual_inputs}"
            )
        if actual_outputs and [x["name"] for x in actual_outputs] != exp_out_names:
            raise RuntimeError(
                f"Output name mismatch for {name}: manifest={exp_out_names}, metadata={actual_outputs}"
            )

        if spec_cfg["kind"] == "rvm":
            r_shapes = [
                tuple(next(i["shape"] for i in entry["inputs"] if i["name"] == f"r{k}i"))
                for k in (1, 2, 3, 4)
            ]
            verify_and_benchmark_rvm(
                mlmodelc_path=mlmodelc_path,
                height=spec_cfg["height"],
                width=spec_cfg["width"],
                r_shapes=r_shapes,
                warmup=warmup,
                iters=iters,
            )
        else:
            verify_and_benchmark_dav2(
                mlmodelc_path=mlmodelc_path,
                height=spec_cfg["height"],
                width=spec_cfg["width"],
                warmup=warmup,
                iters=iters,
            )
        print(f"    SHA-256 OK ({actual_sha[:12]}...), size={entry['bundle_size_mb']} MB")

    print("==> All 3 compiled CoreML models verified successfully.")


def parse_args() -> argparse.Namespace:
    repo_root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description="Convert and verify CoreML models for Open 360 Link.")
    parser.add_argument(
        "--cache-dir",
        type=Path,
        default=Path("/Volumes/1TB SSD/open-360-link-ml-cache"),
    )
    parser.add_argument(
        "--models-dir",
        type=Path,
        default=repo_root / "macos" / "Open360LinkMenuBar" / "Models",
    )
    parser.add_argument("--verify", action="store_true", help="Verify existing .mlmodelc bundles only.")
    parser.add_argument("--force", action="store_true", help="Force re-conversion and re-compilation.")
    parser.add_argument("--warmup", type=int, default=5)
    parser.add_argument("--iters", type=int, default=30)
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    if args.verify:
        run_verify_only(args.models_dir, warmup=args.warmup, iters=args.iters)
        return

    ensure_ssd_cache_mounted(args.cache_dir)
    args.models_dir.mkdir(parents=True, exist_ok=True)

    import torch
    import torchvision
    import transformers

    print(
        f"==> Environment: python={sys.version.split()[0]} torch={torch.__version__} "
        f"torchvision={torchvision.__version__} coremltools={ct.__version__} "
        f"transformers={transformers.__version__} numpy={np.__version__}"
    )

    entries: list[dict[str, Any]] = []
    for spec_cfg in MODEL_SPECS:
        if spec_cfg["kind"] == "rvm":
            entries.append(convert_rvm_model(spec_cfg, args.cache_dir, args.models_dir, args.force))
        else:
            entries.append(convert_dav2_model(spec_cfg, args.cache_dir, args.models_dir, args.force))

    manifest = {
        "schema_version": 1,
        "generated_at_utc": datetime.now(timezone.utc).isoformat(),
        "host": {
            "platform": platform.platform(),
            "machine": platform.machine(),
            "python": sys.version.split()[0],
            "torch": torch.__version__,
            "torchvision": torchvision.__version__,
            "coremltools": ct.__version__,
            "transformers": transformers.__version__,
            "numpy": np.__version__,
        },
        "models": entries,
    }

    manifest_path = args.models_dir / MANIFEST_FILENAME
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    print(f"==> Wrote manifest: {manifest_path}")

    cleanup_mlpackages(args.cache_dir)
    print("==> Done converting, compiling, verifying, and cleaning intermediate .mlpackage files.")


if __name__ == "__main__":
    main()
