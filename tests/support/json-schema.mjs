// Zero-dependency JSON Schema validator supporting the exact keyword subset used in protocol/.
// unknownKeywords reports any unsupported keyword so constraints are never silently ignored.
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";

/** Constraint keywords supported by this validator. */
const KEYWORDS = new Set(["type", "const", "enum", "properties", "required", "additionalProperties", "minProperties", "items", "minItems", "maxItems", "minLength", "maxLength", "pattern", "minimum", "maximum", "multipleOf", "oneOf", "anyOf", "$ref", "$defs"]);
/** Annotation-only keywords (plus any x-* extension keyword). */
const ANNOTATIONS = new Set(["$schema", "$id", "title", "description", "examples"]);

const isObject = (v) => !!v && typeof v === "object" && !Array.isArray(v);
const typeOf = (v) => (v === null ? "null" : Array.isArray(v) ? "array" : Number.isInteger(v) ? "integer" : typeof v);
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);

/** Load all *.schema.json files in a directory as a Map of filename -> parsed schema. */
export function loadSchemas(dir) {
	const out = new Map();
	for (const f of readdirSync(dir).filter((x) => x.endsWith(".schema.json")).sort()) out.set(f, JSON.parse(readFileSync(join(dir, f), "utf8")));
	return out;
}

/** Resolve "file#/$defs/name" or "#/$defs/name" -> [targetFile, schemaNode]; throws if missing. */
export function resolveRef(schemas, file, ref) {
	const [name, pointer = ""] = ref.split("#");
	const target = name || file;
	let node = schemas.get(target);
	if (!node) throw new Error(`${file}: $ref ${ref} points to missing file`);
	for (const part of pointer.split("/").filter(Boolean)) {
		node = node?.[part.replace(/~1/g, "/").replace(/~0/g, "~")];
		if (node === undefined) throw new Error(`${file}: $ref ${ref} not found`);
	}
	return [target, node];
}

/** Return descriptions of any unknown keywords or unresolved $ref pointers in a schema tree. */
export function unknownKeywords(schemas, file, schema, path = "#") {
	const out = [];
	if (!isObject(schema)) return [`${file}${path}: expected a schema object`];
	for (const [k, v] of Object.entries(schema)) {
		if (ANNOTATIONS.has(k) || k.startsWith("x-")) continue;
		if (!KEYWORDS.has(k)) {
			out.push(`${file}${path}: unknown keyword ${k}`);
			continue;
		}
		if (k === "$ref") {
			try {
				resolveRef(schemas, file, v);
			} catch (e) {
				out.push(e.message);
			}
		} else if (k === "properties" || k === "$defs") for (const [name, sub] of Object.entries(v)) out.push(...unknownKeywords(schemas, file, sub, `${path}/${k}/${name}`));
		else if (k === "items" || (k === "additionalProperties" && isObject(v))) out.push(...unknownKeywords(schemas, file, v, `${path}/${k}`));
		else if (k === "oneOf" || k === "anyOf") v.forEach((sub, i) => out.push(...unknownKeywords(schemas, file, sub, `${path}/${k}/${i}`)));
	}
	return out;
}

/** Validate a value against a schema node, returning an array of error messages (empty = valid). */
export function validate(schemas, file, schema, value, at = "$") {
	const errors = [];
	const fail = (why) => errors.push(`${at}: ${why}`);
	if (schema.$ref) {
		const [f, target] = resolveRef(schemas, file, schema.$ref);
		errors.push(...validate(schemas, f, target, value, at));
	}
	if (schema.type !== undefined) {
		const want = Array.isArray(schema.type) ? schema.type : [schema.type];
		const got = typeOf(value);
		if (!want.includes(got) && !(got === "integer" && want.includes("number"))) fail(`expected ${want.join(" or ")}, got ${got}`);
	}
	if ("const" in schema && !same(schema.const, value)) fail(`expected ${JSON.stringify(schema.const)}`);
	if (schema.enum && !schema.enum.some((x) => same(x, value))) fail(`${JSON.stringify(value)} is not in ${JSON.stringify(schema.enum)}`);
	if (typeof value === "string") {
		// Count Unicode code points (not UTF-16 code units) per JSON Schema 2020-12.
		const length = schema.minLength !== undefined || schema.maxLength !== undefined ? [...value].length : 0;
		if (schema.minLength !== undefined && length < schema.minLength) fail(`shorter than ${schema.minLength} characters`);
		if (schema.maxLength !== undefined && length > schema.maxLength) fail(`longer than ${schema.maxLength} characters`);
		if (schema.pattern !== undefined && !new RegExp(schema.pattern, "u").test(value)) fail(`does not match ${schema.pattern}`);
	}
	if (typeof value === "number") {
		if (schema.minimum !== undefined && value < schema.minimum) fail(`less than ${schema.minimum}`);
		if (schema.maximum !== undefined && value > schema.maximum) fail(`greater than ${schema.maximum}`);
		if (schema.multipleOf !== undefined && value % schema.multipleOf !== 0) fail(`not a multiple of ${schema.multipleOf}`);
	}
	if (Array.isArray(value)) {
		if (schema.minItems !== undefined && value.length < schema.minItems) fail(`fewer than ${schema.minItems} items`);
		if (schema.maxItems !== undefined && value.length > schema.maxItems) fail(`more than ${schema.maxItems} items`);
		if (schema.items) value.forEach((v, i) => errors.push(...validate(schemas, file, schema.items, v, `${at}[${i}]`)));
	}
	if (isObject(value)) {
		const props = schema.properties ?? {};
		// Check own properties only so prototype names (constructor, toString) never match schema fields.
		for (const k of schema.required ?? []) if (!Object.hasOwn(value, k)) fail(`missing required field ${k}`);
		if (schema.minProperties !== undefined && Object.keys(value).length < schema.minProperties) fail(`fewer than ${schema.minProperties} properties`);
		for (const [k, v] of Object.entries(value)) {
			if (Object.hasOwn(props, k)) errors.push(...validate(schemas, file, props[k], v, `${at}.${k}`));
			else if (schema.additionalProperties === false) fail(`unexpected property ${k}`);
			else if (isObject(schema.additionalProperties)) errors.push(...validate(schemas, file, schema.additionalProperties, v, `${at}.${k}`));
		}
	}
	if (schema.oneOf) {
		const results = schema.oneOf.map((sub) => validate(schemas, file, sub, value, at));
		const ok = results.filter((r) => !r.length).length;
		if (ok === 0) fail(`matched none of oneOf (closest: ${results.sort((a, b) => a.length - b.length)[0].slice(0, 3).join("; ")})`);
		else if (ok > 1) fail(`matched ${ok} of oneOf, expected exactly 1`);
	}
	if (schema.anyOf && !schema.anyOf.some((sub) => !validate(schemas, file, sub, value, at).length)) fail("matched none of anyOf");
	return errors;
}

/** Validate a value against a schema file and optional $defs entry (omit name to validate against root oneOf). */
export function check(schemas, file, name, value) {
	const root = schemas.get(file);
	if (!root) throw new Error(`missing schema file ${file}`);
	const schema = name ? root.$defs?.[name] : root;
	if (!schema) throw new Error(`missing definition ${name} in ${file}`);
	return validate(schemas, file, schema, value);
}
