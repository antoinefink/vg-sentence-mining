"""Offline installer regression tests. Run in Docker; no model packages needed."""
import errno
import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import types
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[2] / "Sources/MiningSpeech/Resources/install_model.py"
spec = importlib.util.spec_from_file_location("install_model", SCRIPT)
installer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(installer)


class InstallerTests(unittest.TestCase):
    def download_cohere(self, root, content, free):
        model = "cohere-transcribe-2.0"
        repository, revision, filename = installer.MODELS[model]
        (root / "SpeechRuntime").mkdir(parents=True, exist_ok=True)
        expected = b"good"
        asset = types.SimpleNamespace(rfilename=filename, size=None, lfs=None)
        info = lambda *args, **kwargs: types.SimpleNamespace(sha=revision, siblings=[asset])

        def fetch(repo, name, revision, local_dir, **kwargs):
            self.assertEqual(repo, repository)
            local_dir.mkdir(parents=True, exist_ok=True)
            target = local_dir / name
            target.write_bytes(content)
            return str(target)

        hf = types.SimpleNamespace(HfApi=lambda **kwargs: types.SimpleNamespace(model_info=info), hf_hub_download=fetch)
        with patch.object(Path, "home", return_value=root), \
                patch.object(installer, "COHERE_SIZE", len(expected)), \
                patch.object(installer, "COHERE_SHA256", hashlib.sha256(expected).hexdigest()), \
                patch("shutil.disk_usage", return_value=types.SimpleNamespace(free=free)), \
                patch.dict("sys.modules", {
                    "huggingface_hub": hf, "tqdm": types.ModuleType("tqdm"), "tqdm.auto": types.SimpleNamespace(tqdm=object),
                    "numpy": types.ModuleType("numpy"), "transcribe_cpp": types.ModuleType("transcribe_cpp"),
                }), patch.object(installer, "emit"):
            installer.download(root, model)

    def test_cohere_checks_pinned_weights_without_remote_metadata(self):
        for invalid in [b"bad!", b"x"]:
            with self.subTest(invalid=invalid), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                with self.assertRaises(ValueError):
                    self.download_cohere(root, invalid, free=10)
                self.assertFalse((root / "SpeechRuntime/manifest.json").exists())
                self.assertEqual(list((root / "Models").rglob("*.gguf")), [])

    def test_cohere_preflight_accounts_for_partial_downloads(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            with self.assertRaises(OSError) as caught:
                self.download_cohere(root, b"good", free=2)
            self.assertEqual(caught.exception.errno, errno.ENOSPC)
            self.assertFalse((root / "SpeechRuntime/manifest.json").exists())
            model = "cohere-transcribe-2.0"
            revision = installer.MODELS[model][1]
            cache = root / "Models" / model / revision / ".cache/huggingface/download"
            cache.mkdir(parents=True, exist_ok=True)
            (cache / "stale.incomplete").write_bytes(b"oversized")
            (root / "other").write_bytes(b"go")
            (cache / "link.incomplete").symlink_to(root / "other")
            with self.assertRaises(OSError) as caught:
                self.download_cohere(root, b"good", free=2)
            self.assertEqual(caught.exception.errno, errno.ENOSPC)
            (cache / "weights.incomplete").write_bytes(b"go")
            self.download_cohere(root, b"good", free=2)
            self.assertTrue((root / "SpeechRuntime/manifest.json").exists())

    def test_installs_remain_portable_through_a_symlinked_destination(self):
        with tempfile.TemporaryDirectory() as tmp:
            parent = Path(tmp)
            real = parent / "actual"
            alias = parent / "alias"
            runtime = real / "SpeechRuntime"
            interpreter = runtime / "Python/bin/python"
            interpreter.parent.mkdir(parents=True)
            interpreter.write_bytes(b"fixture")
            link = Path("SpeechRuntime/Environments/cohere-transcribe-2.0/.venv/bin/python")
            (real / link).parent.mkdir(parents=True)
            (real / link).symlink_to(interpreter)
            alias.symlink_to(real)
            self.download_cohere(alias, b"good", free=10)
            moved = real.rename(parent / "moved")
            self.assertEqual((moved / link).read_bytes(), b"fixture")

    def test_cohere_reuses_verified_handy_weights_without_downloading(self):
        model = "cohere-transcribe-2.0"
        repository, revision, filename = installer.MODELS[model]
        content = b"handy model fixture"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "SpeechRuntime").mkdir()
            hub = root / ".cache/huggingface/hub" / ("models--" + repository.replace("/", "--"))
            cached = hub / "snapshots" / revision / filename
            cached.parent.mkdir(parents=True)
            cached.write_bytes(content)
            with patch.object(Path, "home", return_value=root), patch("shutil.disk_usage", side_effect=AssertionError), \
                    patch.object(installer, "COHERE_SIZE", len(content)), \
                    patch.object(installer, "COHERE_SHA256", hashlib.sha256(content).hexdigest()), \
                    patch.dict("sys.modules", {
                        "huggingface_hub": types.SimpleNamespace(HfApi=None, hf_hub_download=None),
                        "tqdm": types.ModuleType("tqdm"), "tqdm.auto": types.SimpleNamespace(tqdm=object),
                        "numpy": types.ModuleType("numpy"), "transcribe_cpp": types.ModuleType("transcribe_cpp"),
                    }), patch.object(installer, "emit"):
                installer.download(root, model)
            manifest = json.loads((root / "SpeechRuntime/manifest.json").read_text())
            installed = root / "Models" / manifest["models"][model]["path"]
            self.assertTrue(installed.samefile(cached))
            cached.unlink()
            self.assertEqual(installed.read_bytes(), content)

    def test_cohere_does_not_link_invalid_cache_contents(self):
        repository, revision, filename = installer.MODELS["cohere-transcribe-2.0"]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cached = root / ".cache/huggingface/hub" / ("models--" + repository.replace("/", "--")) / "snapshots" / revision / filename
            cached.parent.mkdir(parents=True)
            cached.write_bytes(b"corrupt")
            installed = root / "Models" / filename
            with patch.object(Path, "home", return_value=root), patch.object(installer, "COHERE_SIZE", 7), patch.object(installer, "emit"):
                self.assertFalse(installer.reuse_cohere(installed, repository, revision))
                self.assertFalse(installed.exists())
                self.assertEqual(cached.read_bytes(), b"corrupt")

    def test_cohere_can_download_after_a_broken_cache_and_invalid_shared_install(self):
        repository, revision, filename = installer.MODELS["cohere-transcribe-2.0"]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cached = root / ".cache/huggingface/hub" / ("models--" + repository.replace("/", "--")) / "snapshots" / revision / filename
            cached.parent.mkdir(parents=True)
            cached.symlink_to(cached)
            original = root / "original-weights"
            original.write_bytes(b"corrupt")
            installed = root / filename
            installed.hardlink_to(original)
            with patch.object(Path, "home", return_value=root), patch.object(installer, "COHERE_SIZE", 7), patch.object(installer, "emit"):
                self.assertFalse(installer.reuse_cohere(installed, repository, revision))
            self.assertFalse(installed.exists())
            self.assertEqual(original.read_bytes(), b"corrupt")

    def test_only_the_requested_model_is_downloaded_and_published(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "SpeechRuntime").mkdir()
            calls = []
            content = b"verified model bytes"
            asset = types.SimpleNamespace(rfilename="model.safetensors", size=len(content),
                                          lfs=types.SimpleNamespace(sha256=hashlib.sha256(content).hexdigest()))

            def info(repo, revision, files_metadata):
                calls.append(repo)
                return types.SimpleNamespace(sha=revision, siblings=[asset])

            def fetch(repo, name, revision, local_dir, **kwargs):
                local_dir.mkdir(parents=True, exist_ok=True)
                target = local_dir / name
                target.write_bytes(content)
                return str(target)

            hf = types.SimpleNamespace(HfApi=lambda **kwargs: types.SimpleNamespace(model_info=info), hf_hub_download=fetch)
            with patch.dict("sys.modules", {"huggingface_hub": hf, "tqdm": types.ModuleType("tqdm"),
                                           "tqdm.auto": types.SimpleNamespace(tqdm=object), "mlx_whisper": types.ModuleType("mlx_whisper")}), \
                    patch.object(installer, "emit"):
                installer.download(root, "whisper-large-v3")
            self.assertEqual(calls, [installer.MODELS["whisper-large-v3"][0]])
            manifest = json.loads((root / "SpeechRuntime/manifest.json").read_text())
            self.assertEqual(set(manifest["models"]), {"whisper-large-v3"})

    def test_failed_download_preserves_existing_models_and_retry_succeeds(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            runtime = root / "SpeechRuntime"
            runtime.mkdir()
            existing = {"protocol": 1, "models": {"parakeet-ultra": {"path": "existing"}}, "native": {"library": "keep"}}
            path = runtime / "manifest.json"
            path.write_text(json.dumps(existing))
            asset = types.SimpleNamespace(rfilename="model.safetensors", size=4,
                                          lfs=types.SimpleNamespace(sha256="0" * 64))

            def fetch(repo, name, revision, local_dir, **kwargs):
                local_dir.mkdir(parents=True, exist_ok=True)
                target = local_dir / name
                target.write_bytes(b"bad!")
                return str(target)

            api = types.SimpleNamespace(model_info=lambda repo, revision, **kwargs: types.SimpleNamespace(sha=revision, siblings=[asset]))
            hf = types.SimpleNamespace(HfApi=lambda **kwargs: api, hf_hub_download=fetch)
            with patch.dict("sys.modules", {"huggingface_hub": hf, "tqdm": types.ModuleType("tqdm"),
                                           "tqdm.auto": types.SimpleNamespace(tqdm=object)}), patch.object(installer, "emit"):
                with self.assertRaisesRegex(ValueError, "verified"):
                    installer.download(root, "whisper-large-v3")
            self.assertEqual(json.loads(path.read_text()), existing)
            installer.publish(runtime, {"whisper-large-v3": {"path": "new"}}, "whisper-large-v3")
            self.assertEqual(set(json.loads(path.read_text())["models"]), {"parakeet-ultra", "whisper-large-v3"})
            self.assertEqual(json.loads(path.read_text())["native"], existing["native"])

    def test_qwen_requires_its_aligner_and_invalid_models_are_rejected(self):
        self.assertEqual(installer.required_models("qwen3-asr-1.7b"), ["qwen3-asr-1.7b", "qwen3-aligner"])
        with self.assertRaises(ValueError):
            installer.required_models("qwen3-aligner")
        with self.assertRaises(ValueError):
            installer.required_models("../other")


if __name__ == "__main__":
    unittest.main()
