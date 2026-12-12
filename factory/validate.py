"""Validate the flat, manually invoked OFS blueprint used by this repository."""

import argparse
import json
import sys
from pathlib import Path, PurePosixPath

import yaml
from jsonschema import Draft202012Validator
from referencing import Registry, Resource


SCHEMAS = Path(__file__).resolve().parent / "schemas"
SCHEMA_URI = "https://open-factory-spec.invalid/"
SCHEMA_NAMES = ("common.schema.json", "factory.schema.json", "worker.schema.json")


class InvalidFactory(ValueError):
    """A factory file or graph breaks a validation rule."""


class UniqueKeyLoader(yaml.SafeLoader):
    """Treat duplicate mapping keys as errors before schema validation."""

    def construct_mapping(self, node, deep=False):
        seen = set()
        for key_node, _ in node.value:
            key = self.construct_object(key_node, deep=deep)
            if not isinstance(key, str):
                raise InvalidFactory(f"mapping key must be a string at line {key_node.start_mark.line + 1}")
            if key in seen:
                raise InvalidFactory(f"duplicate YAML key {key!r} at line {key_node.start_mark.line + 1}")
            seen.add(key)
        return super().construct_mapping(node, deep=deep)


def load_mapping(path, frontmatter=False):
    try:
        content = path.read_text(encoding="utf-8")
        if frontmatter:
            lines = content.splitlines()
            if not lines or lines[0] != "---" or "---" not in lines[1:]:
                raise InvalidFactory("expected YAML frontmatter delimited by ---")
            end = lines.index("---", 1)
            if not any(line.strip() for line in lines[end + 1:]):
                raise InvalidFactory("worker instructions are empty")
            content = "\n".join(lines[1:end])
        data = {} if frontmatter and not content.strip() else yaml.load(content, Loader=UniqueKeyLoader)
        if not isinstance(data, dict):
            raise InvalidFactory("expected a YAML mapping")
        return data
    except (OSError, ValueError, yaml.YAMLError) as error:
        raise InvalidFactory(f"{path}: {error}") from error


def schemas():
    documents = {}
    for name in SCHEMA_NAMES:
        data = json.loads((SCHEMAS / name).read_text(encoding="utf-8"))
        Draft202012Validator.check_schema(data)
        documents[name] = {"$id": SCHEMA_URI + name, **data}
    registry = Registry().with_resources(
        (data["$id"], Resource.from_contents(data)) for data in documents.values()
    )
    return {name: Draft202012Validator(data, registry=registry) for name, data in documents.items()}


def check_schema(validator, data, path):
    errors = sorted(validator.iter_errors(data), key=lambda error: error.json_path)
    if errors:
        first = errors[0]
        raise InvalidFactory(f"{path} {first.json_path}: {first.message}")


def local_file(root, relative):
    path = PurePosixPath(relative)
    if path.is_absolute() or ".." in path.parts or ":" in relative or "\\" in relative:
        raise InvalidFactory(f"invalid local path: {relative}")
    current = root
    for part in path.parts:
        current = current / part
        if current.is_symlink():
            raise InvalidFactory(f"symlink is unsupported: {relative}")
    if not current.is_file():
        raise InvalidFactory(f"missing file: {relative}")
    return current


def edge_targets(edges):
    if isinstance(edges, str):
        return [edges]
    return [edge["stage"] for edge in edges]


def check_graph(root, blueprint, workers):
    stages = blueprint["stages"]
    starts = edge_targets(blueprint["start"]["to"])
    for start in starts:
        if start not in stages:
            raise InvalidFactory(f"invalid entry stage: {start}")
    graph = {}
    for name, stage in stages.items():
        if "stages" in stage:
            raise InvalidFactory(f"{name}: nested scopes are outside the pilot")
        if stage["worker"] not in workers:
            raise InvalidFactory(f"{name}: unknown worker {stage['worker']!r}")
        prompt = stage["prompt"]
        if isinstance(prompt, dict):
            local_file(root, prompt["file"])
        edges = edge_targets(stage["to"])
        for target in edges:
            if target != "end" and target not in stages:
                raise InvalidFactory(f"{name}: invalid transition to {target!r}")
        graph[name] = edges

    # Grow the set backwards so revision loops with an exit remain valid.
    can_finish = {"end"}
    while True:
        upstream = {name for name, targets in graph.items() if can_finish.intersection(targets)}
        missing = upstream - can_finish
        if not missing:
            break
        can_finish.update(missing)
    stranded = sorted(set(stages) - can_finish)
    if stranded:
        raise InvalidFactory(f"end is unreachable from: {', '.join(stranded)}")


def validate(root):
    validators = schemas()
    path = local_file(root, "factory.yaml")
    factory = load_mapping(path)
    check_schema(validators["factory.schema.json"], factory, path)
    blueprint = factory.get("blueprint")
    if blueprint is None:
        raise InvalidFactory("the pilot requires a blueprint")
    for resource in ("automations", "runners", "webhooks", "scorers", "benchmarks"):
        if (root / resource).exists():
            raise InvalidFactory(f"{resource}: resource type is outside the pilot")

    workers = {}
    for path in sorted((root / "workers").glob("*/worker.md")):
        relative = path.relative_to(root).as_posix()
        path = local_file(root, relative)
        worker = load_mapping(path, frontmatter=True)
        check_schema(validators["worker.schema.json"], worker, path)
        if "spawnableBy" in worker:
            raise InvalidFactory(f"{path}: spawnableBy is invalid with a blueprint")
        workers[path.parent.name] = worker.get("workerRole") or "custom"
        if worker.get("runner"):
            raise InvalidFactory(f"{path}: runner references are outside the pilot")
    foremen = [name for name, role in workers.items() if role == "foreman"]
    if len(foremen) != 1 or foremen[0] != blueprint["worker"]:
        raise InvalidFactory("the blueprint must use the tree's sole foreman as its root worker")
    reviewers = [name for name, role in workers.items() if role == "review"]
    if len(reviewers) != 1:
        raise InvalidFactory("the pilot requires exactly one reviewer")
    if blueprint["stages"].get("review", {}).get("worker") != reviewers[0]:
        raise InvalidFactory("the review stage must use the independent reviewer")
    if factory["workerDefaults"].get("runner"):
        raise InvalidFactory("workerDefaults runner references are outside the pilot")
    check_graph(root, blueprint, workers)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path, nargs="?", default=SCHEMAS.parent)
    root = parser.parse_args().root
    try:
        validate(root)
    except (OSError, ValueError) as error:
        print(f"Invalid factory: {error}", file=sys.stderr)
        return 1
    print("Valid OFS 0.1 pilot definition")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
