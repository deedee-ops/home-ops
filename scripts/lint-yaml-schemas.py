#!/usr/bin/env python3
"""Validate YAML documents against their yaml-language-server schemas.

Every YAML document must start with a `# yaml-language-server: $schema=<url>`
header whose URL begins with one of the `allowOnlyURLs` prefixes from
`.ylsconfig`. The URL must resolve, and the document must validate against
it. Templates (`*.j2`) only get the header check. Files matching
`ignoreFiles` are skipped.

Schemas are cached on disk. Every run sends a HEAD request per schema URL and
downloads it again only when its Content-Length differs from the cached copy.
"""

import argparse
import concurrent.futures
import contextlib
import fnmatch
import hashlib
import json
import os
import re
import subprocess
import sys
import threading
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

import jsonschema
import referencing
import referencing.exceptions
import referencing.jsonschema
import yaml

EXTENSIONS = (".yaml", ".yml", ".yaml.j2", ".yml.j2")
TEMPLATE_SUFFIX = ".j2"
HEADER_PREFIX = "# yaml-language-server:"
HEADER_RE = re.compile(r"^# yaml-language-server: \$schema=(\S+)\s*$")
DOC_SEPARATOR_RE = re.compile(r"^---\s*$")
USER_AGENT = "home-ops-lint-yaml-schemas"
MAX_MESSAGE = 300
# Flux postBuild / compose variable; `$${VAR}` is an escaped literal
SUBSTITUTION_RE = re.compile(r"(?<!\$)\$\{[A-Za-z_][A-Za-z0-9_]*")


class Yaml12:
    """YAML 1.2 core schema, as yaml-language-server reads it.

    PyYAML follows YAML 1.1, which turns yes/no/on/off into booleans and
    dates into timestamps. Here those stay strings, and unknown local tags
    (`!env_var`) give plain values.
    """

    def construct_undefined(self, node):
        if isinstance(node, yaml.MappingNode):
            return self.construct_mapping(node)
        if isinstance(node, yaml.SequenceNode):
            return self.construct_sequence(node)
        return self.construct_scalar(node)


class FastLoader(Yaml12, getattr(yaml, "CSafeLoader", yaml.SafeLoader)):
    pass


class Loader(Yaml12, yaml.SafeLoader):
    """Slow path: anchors may be redefined (YAML 1.2), libyaml refuses that."""

    def compose_node(self, parent, index):
        if not self.check_event(yaml.AliasEvent):
            self.anchors.pop(self.peek_event().anchor, None)
        return super().compose_node(parent, index)


for _loader in (FastLoader, Loader):
    _loader.yaml_implicit_resolvers = {}
    for _tag, _regexp, _first in (
        ("bool", r"^(?:true|True|TRUE|false|False|FALSE)$", "tTfF"),
        ("int", r"^(?:[-+]?[0-9]+|0o[0-7]+|0x[0-9a-fA-F]+)$", "-+0123456789"),
        (
            "float",
            r"^(?:[-+]?(?:\.[0-9]+|[0-9]+(?:\.[0-9]*)?)(?:[eE][-+]?[0-9]+)?"
            r"|[-+]?\.(?:inf|Inf|INF)|\.(?:nan|NaN|NAN))$",
            "-+0123456789.",
        ),
        ("null", r"^(?:~|null|Null|NULL|)$", ["~", "n", "N", ""]),
        ("merge", r"^<<$", "<"),
    ):
        _loader.add_implicit_resolver(f"tag:yaml.org,2002:{_tag}", re.compile(_regexp), list(_first))
    _loader.add_constructor(None, Yaml12.construct_undefined)


def load_yaml(text: str):
    """Return (node, data) of a single YAML document."""
    for cls in (FastLoader, Loader):
        loader = cls(text)
        try:
            node = loader.get_single_node()
            return node, loader.construct_document(node) if node is not None else None
        except yaml.composer.ComposerError as exc:
            if cls is Loader or "duplicate anchor" not in str(exc):
                raise
        finally:
            loader.dispose()
    raise AssertionError("unreachable")


class KeepMethodRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Follow redirects without turning HEAD into GET."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        new = super().redirect_request(req, fp, code, msg, headers, newurl)
        if new is not None:
            new.method = req.get_method()
        return new


class SchemaError(Exception):
    pass


def write_atomic(path: Path, data: bytes) -> None:
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{threading.get_ident()}")
    tmp.write_bytes(data)
    os.replace(tmp, path)


class SchemaStore:
    """Schemas by URL: in memory for the run, on disk across runs."""

    def __init__(self, cache_dir: Path, timeout: float):
        self.cache_dir = cache_dir
        self.timeout = timeout
        self.opener = urllib.request.build_opener(KeepMethodRedirectHandler)
        self.lock = threading.Lock()
        self.results: dict[str, concurrent.futures.Future] = {}
        self.resources: dict[str, referencing.Resource] = {}

    def get(self, url: str) -> tuple[dict, str]:
        """Return (schema, final URL); raise SchemaError."""
        with self.lock:
            future = self.results.get(url)
            owner = future is None
            if owner:
                future = self.results[url] = concurrent.futures.Future()
        if owner:
            try:
                future.set_result(self._fetch(url))
            except Exception as exc:  # reported per document
                future.set_exception(exc if isinstance(exc, SchemaError) else SchemaError(str(exc)))
        return future.result()

    def _open(self, url: str, method: str):
        request = urllib.request.Request(
            url,
            method=method,
            headers={"User-Agent": USER_AGENT, "Accept-Encoding": "identity"},
        )
        return self.opener.open(request, timeout=self.timeout)

    def _fetch(self, url: str) -> tuple[dict, str]:
        key = hashlib.sha256(url.encode()).hexdigest()
        body_path = self.cache_dir / f"{key}.json"
        meta_path = self.cache_dir / f"{key}.meta.json"

        size = None
        final_url = url
        try:
            with self._open(url, "HEAD") as response:
                final_url = response.geturl()
                size = response.headers.get("Content-Length")
        except urllib.error.HTTPError as exc:
            if exc.code not in (405, 501):  # no HEAD support: fall back to GET below
                raise SchemaError(f"HTTP {exc.code} {exc.reason}") from None
        except (urllib.error.URLError, OSError) as exc:
            raise SchemaError(f"unreachable: {getattr(exc, 'reason', exc)}") from None

        body = None
        if size is not None and body_path.is_file() and meta_path.is_file():
            try:
                meta = json.loads(meta_path.read_text())
                if meta.get("url") == url and str(meta.get("size")) == size:
                    body = body_path.read_bytes()
            except (OSError, ValueError):
                body = None

        if body is None:
            try:
                with self._open(url, "GET") as response:
                    final_url = response.geturl()
                    body = response.read()
            except urllib.error.HTTPError as exc:
                raise SchemaError(f"HTTP {exc.code} {exc.reason}") from None
            except (urllib.error.URLError, OSError) as exc:
                raise SchemaError(f"unreachable: {getattr(exc, 'reason', exc)}") from None
            try:
                json.loads(body)
            except ValueError as exc:
                raise SchemaError(f"not valid JSON: {exc}") from None
            self.cache_dir.mkdir(parents=True, exist_ok=True)
            write_atomic(body_path, body)
            write_atomic(meta_path, json.dumps({"url": url, "size": len(body)}).encode())

        try:
            schema = json.loads(body)
        except ValueError as exc:
            raise SchemaError(f"not valid JSON: {exc}") from None
        if not isinstance(schema, dict):
            raise SchemaError("not a JSON schema object")
        return schema, final_url

    def resource(self, uri: str) -> referencing.Resource:
        with self.lock:
            if uri in self.resources:
                return self.resources[uri]
        schema, _ = self.get(uri)
        resource = referencing.Resource.from_contents(schema, default_specification=referencing.jsonschema.DRAFT7)
        with self.lock:
            return self.resources.setdefault(uri, resource)

    def retrieve(self, uri: str) -> referencing.Resource:
        """`referencing` hook for remote $refs inside schemas."""
        try:
            return self.resource(uri)
        except SchemaError as exc:
            raise referencing.exceptions.NoSuchResource(ref=uri) from exc


class Linter:
    def __init__(self, root: Path, config: dict, store: SchemaStore):
        self.root = root
        self.ignore = config.get("ignoreFiles", [])
        self.allowed = [p.rstrip("/") for p in config.get("allowOnlyURLs", [])]
        self.store = store
        self.registry = referencing.Registry(retrieve=store.retrieve)
        self.validators: dict[str, jsonschema.protocols.Validator] = {}
        self.errors = 0

    def error(self, path: str, line: int, message: str) -> None:
        self.errors += 1
        print(f"❌ {path}:{line}: {message}")

    def is_ignored(self, rel: str) -> bool:
        return not rel.endswith(EXTENSIONS) or any(fnmatch.fnmatchcase(rel, p) for p in self.ignore)

    def is_allowed(self, url: str) -> bool:
        return any(url == p or url.startswith(p + "/") for p in self.allowed)

    def prefetch(self, urls: set[str], jobs: int) -> None:
        """Fetch schemas and the remote schemas they $ref, in parallel, into one crawled registry.

        Fetch errors are reported per document later on.
        """
        seen: set[str] = set()
        pending = set(urls)
        with concurrent.futures.ThreadPoolExecutor(jobs) as pool:
            while pending:
                seen |= pending
                futures = {url: pool.submit(self.store.get, url) for url in pending}
                pending = set()
                for url, future in futures.items():
                    if future.exception() is None:
                        schema, _ = future.result()
                        base = schema.get("$id") if isinstance(schema.get("$id"), str) else url
                        pending |= remote_refs(schema, base) - seen
        resources = []
        for url in seen:
            with contextlib.suppress(SchemaError):
                resources.append((url, self.store.resource(url)))
        self.registry = self.registry.with_resources(resources).crawl()

    def validator(self, url: str):
        if url not in self.validators:
            schema, final_url = self.store.get(url)
            if final_url != url:
                raise SchemaError(f"redirects to {final_url}, use that URL")
            cls = jsonschema.validators.validator_for(schema, default=jsonschema.Draft7Validator)
            registry = self.registry
            if url not in registry:
                registry = registry.with_resource(url, self.store.resource(url))
            # validate through a $ref, so relative $refs resolve against the schema URL
            self.validators[url] = cls({"$ref": url}, registry=registry)
        return self.validators[url]

    @staticmethod
    def split_documents(text: str) -> list[tuple[int, list[str]]]:
        """Return (first line index, lines) for each `---` separated chunk."""
        chunks: list[tuple[int, list[str]]] = [(0, [])]
        for index, line in enumerate(text.splitlines()):
            if DOC_SEPARATOR_RE.match(line):
                chunks.append((index + 1, []))
            else:
                chunks[-1][1].append(line)
        return chunks

    @staticmethod
    def parse_header(lines: list[str]) -> tuple[int | None, str | None, bool]:
        """Find the header among the leading comments.

        Returns (line offset, URL, misplaced): misplaced is True when a header
        only appears after the document content started.
        """
        for offset, line in enumerate(lines):
            stripped = line.strip()
            if line.startswith(HEADER_PREFIX):
                match = HEADER_RE.match(line)
                return offset, match.group(1) if match else None, False
            if stripped and not stripped.startswith("#"):
                break
        misplaced = any(line.lstrip().startswith(HEADER_PREFIX) for line in lines)
        return None, None, misplaced

    def check_file(self, rel: str) -> list[tuple[str, int, int, str, str]]:
        """Check headers; return documents to validate as (path, doc, line, url, text)."""
        try:
            text = (self.root / rel).read_text()
        except (OSError, UnicodeDecodeError) as exc:
            self.error(rel, 1, f"cannot read: {exc}")
            return []

        documents = []
        number = 0
        for start, lines in self.split_documents(text):
            if not any(line.strip() for line in lines):
                continue
            has_content = any(line.strip() and not line.lstrip().startswith("#") for line in lines)
            offset, url, misplaced = self.parse_header(lines)
            if not has_content and offset is None:
                continue  # comments only, e.g. `# yamllint disable` before `---`
            number += 1
            line = start + (offset or 0) + 1
            if offset is None:
                where = "is not at the top of" if misplaced else "missing in"
                self.error(rel, start + 1, f"yaml-language-server $schema header {where} document {number}")
            elif url is None:
                self.error(
                    rel, line, f"malformed header in document {number}, expected `{HEADER_PREFIX} $schema=<url>`"
                )
            elif not self.is_allowed(url):
                self.error(rel, line, f"$schema URL {url} is not allowed (.ylsconfig allowOnlyURLs)")
            else:
                documents.append((rel, number, start, url, "\n".join(lines)))
        if number == 0:
            self.error(rel, 1, "no YAML document with a yaml-language-server $schema header")
        return documents

    @staticmethod
    def jsonify(value):
        """Mapping keys must be strings in JSON (YAML allows `80: http`)."""
        if isinstance(value, dict):
            return {
                (json.dumps(k) if isinstance(k, bool) or k is None else str(k)): Linter.jsonify(v)
                for k, v in value.items()
            }
        if isinstance(value, list):
            return [Linter.jsonify(v) for v in value]
        return value

    @staticmethod
    def node_line(node, path) -> int:
        for key in path:
            if isinstance(node, yaml.MappingNode):
                for key_node, value_node in node.value:
                    if isinstance(key_node, yaml.ScalarNode) and key_node.value == str(key):
                        node = value_node
                        break
                else:
                    break
            elif isinstance(node, yaml.SequenceNode) and isinstance(key, int) and key < len(node.value):
                node = node.value[key]
            else:
                break
        return node.start_mark.line

    def validate(self, rel: str, number: int, start: int, url: str, text: str) -> None:
        if rel.endswith(TEMPLATE_SUFFIX):
            try:
                self.store.get(url)
            except SchemaError as exc:
                self.error(rel, start + 1, f"document {number}: schema {url}: {exc}")
            return

        try:
            node, data = load_yaml(text)
        except yaml.YAMLError as exc:
            mark = getattr(exc, "problem_mark", None)
            line = start + (mark.line if mark else 0) + 1
            self.error(rel, line, f"document {number}: invalid YAML: {getattr(exc, 'problem', exc)}")
            return

        try:
            validator = self.validator(url)
        except SchemaError as exc:
            self.error(rel, start + 1, f"document {number}: schema {url}: {exc}")
            return
        if node is None:
            return

        try:
            errors = sorted(validator.iter_errors(self.jsonify(data)), key=lambda e: list(map(str, e.absolute_path)))
        except referencing.exceptions.Unresolvable as exc:
            ref, detail, cause = exc.ref, "", exc
            while cause is not None:
                if isinstance(cause, referencing.exceptions.NoSuchResource):
                    ref = cause.ref
                elif isinstance(cause, SchemaError):
                    detail = f": {cause}"
                cause = cause.__cause__ or cause.__context__
            self.error(rel, start + 1, f"document {number}: schema {url}: cannot resolve $ref {ref}{detail}")
            return
        for err in errors:
            if isinstance(err.instance, str) and SUBSTITUTION_RE.search(err.instance):
                continue  # value is only known after substitution
            message = err.message
            if err.context:
                best = jsonschema.exceptions.best_match(err.context)
                message += f" (closest: {best.json_path}: {best.message})"
            if len(message) > MAX_MESSAGE:
                message = message[: MAX_MESSAGE - 3] + "..."
            line = start + self.node_line(node, err.absolute_path) + 1
            self.error(rel, line, f"document {number}: {err.json_path}: {message}")


def remote_refs(schema, base: str) -> set[str]:
    """Remote documents referenced by `$ref` anywhere in a schema."""
    found = set()
    stack = [schema]
    while stack:
        value = stack.pop()
        if isinstance(value, dict):
            ref = value.get("$ref")
            if isinstance(ref, str):
                target = urllib.parse.urldefrag(urllib.parse.urljoin(base, ref)).url
                if target.startswith(("http://", "https://")):
                    found.add(target)
            stack.extend(value.values())
        elif isinstance(value, list):
            stack.extend(value)
    return found


def list_files(root: Path, paths: list[str]) -> list[str]:
    files: set[str] = set()
    for arg in paths:
        path = Path(arg).resolve()
        if path.is_dir():
            output = subprocess.run(
                ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", str(path)],
                cwd=root,
                check=True,
                capture_output=True,
            ).stdout.decode()
            files.update(f for f in output.split("\0") if f and (root / f).is_file())
        elif path.is_file():
            files.add(str(path.relative_to(root)) if path.is_relative_to(root) else str(path))
        else:
            print(f"❌ {arg}: no such file or directory")
            sys.exit(1)
    return sorted(files)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("paths", nargs="*", default=["."], help="files or directories (default: .)")
    parser.add_argument(
        "--cache-dir",
        type=Path,
        default=Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "home-ops" / "yaml-schemas",
        help="schema cache (default: %(default)s)",
    )
    parser.add_argument("--timeout", type=float, default=30, help="HTTP timeout in seconds (default: %(default)s)")
    parser.add_argument("--jobs", type=int, default=16, help="parallel schema downloads (default: %(default)s)")
    args = parser.parse_args()

    root = Path(
        subprocess.run(
            ["git", "rev-parse", "--show-toplevel"], check=True, capture_output=True, text=True
        ).stdout.strip()
    )
    config_path = root / ".ylsconfig"
    config = json.loads(config_path.read_text()) if config_path.is_file() else {}
    linter = Linter(root, config, SchemaStore(args.cache_dir, args.timeout))

    files = [f for f in list_files(root, args.paths) if not linter.is_ignored(f)]
    documents = [doc for rel in files for doc in linter.check_file(rel)]

    linter.prefetch({doc[3] for doc in documents}, args.jobs)

    for document in documents:
        linter.validate(*document)

    if linter.errors:
        print(f"❗ {linter.errors} error(s) in {len(files)} YAML file(s)")
        return 1
    print(f"✅ {len(documents)} YAML document(s) in {len(files)} file(s) match their schemas")
    return 0


if __name__ == "__main__":
    sys.exit(main())
