#!/usr/bin/env python3
"""Makes a car model light enough to draw six at once: joins its parts by material and shrinks its textures.

  python3 tools/pack_car_models.py car.glb GalaxyBluetooth/Models/own-car.glb --texture 1024

The model has to be in metres with y up and its nose toward -z, and stand on y = 0 around x = z = 0. That is how Mapbox reads a bearing of 0.
Needs numpy and Pillow. To change a car, run this on the new model and build the app again. Nothing else refers to its shape.
"""
import argparse
import io
import json
import struct

import numpy as np
from PIL import Image, ImageChops

COUNT = {'SCALAR': 1, 'VEC2': 2, 'VEC3': 3, 'VEC4': 4}
TYPE = {5121: np.uint8, 5123: np.uint16, 5125: np.uint32, 5126: np.float32}


def read(path):
    data = open(path, 'rb').read()
    magic, version, _, length, kind = struct.unpack('<4sIII4s', data[:20])
    assert magic == b'glTF' and version == 2 and kind == b'JSON', 'not a binary glTF 2 file'
    start = 20 + length
    size = struct.unpack('<I', data[start:start + 4])[0]
    return json.loads(data[20:start]), data[start + 8:start + 8 + size]


def matrix(node):
    if 'matrix' in node:
        return np.array(node['matrix'], float).reshape(4, 4).T
    x, y, z, w = node.get('rotation', (0, 0, 0, 1))
    turn = np.array([[1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w)],
                     [2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w)],
                     [2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y)]])
    out = np.eye(4)
    out[:3, :3] = turn * np.array(node.get('scale', (1, 1, 1)), float)
    out[:3, 3] = node.get('translation', (0, 0, 0))
    return out


def pack(source, target, texture):
    doc, blob = read(source)

    def values(index):
        a = doc['accessors'][index]
        view = doc['bufferViews'][a['bufferView']]
        assert 'sparse' not in a and view.get('byteStride') in (None, COUNT[a['type']] * TYPE[a['componentType']]().nbytes), 'interleaved data is not supported'
        start = view.get('byteOffset', 0) + a.get('byteOffset', 0)
        return np.frombuffer(blob, TYPE[a['componentType']], a['count'] * COUNT[a['type']], start).reshape(a['count'], -1)

    parts = {}

    def walk(index, parent):
        node = doc['nodes'][index]
        place = parent @ matrix(node)
        if 'mesh' in node:
            for p in doc['meshes'][node['mesh']]['primitives']:
                at, normal = values(p['attributes']['POSITION']), values(p['attributes']['NORMAL'])
                uv = values(p['attributes']['TEXCOORD_0']) if 'TEXCOORD_0' in p['attributes'] else np.zeros((len(at), 2), np.float32)
                order = values(p['indices']).reshape(-1, 3) if 'indices' in p else np.arange(len(at)).reshape(-1, 3)
                turned = normal @ np.linalg.inv(place[:3, :3])
                turned /= np.maximum(np.linalg.norm(turned, axis=1, keepdims=True), 1e-9)
                if np.linalg.det(place[:3, :3]) < 0:
                    order = order[:, ::-1]
                parts.setdefault(p['material'], []).append((at @ place[:3, :3].T + place[:3, 3], turned, uv, order))
        for child in node.get('children', []):
            walk(child, place)

    for root in doc['scenes'][doc.get('scene', 0)]['nodes']:
        walk(root, np.eye(4))

    body, views, accessors, primitives, materials, images, textures = bytearray(), [], [], [], [], [], []

    def add(data, target_kind=None):
        while len(body) % 4:
            body.append(0)
        views.append({'buffer': 0, 'byteOffset': len(body), 'byteLength': len(data), **({'target': target_kind} if target_kind else {})})
        body.extend(data)
        return len(views) - 1

    def accessor(array, kind, component, target_kind, limits=False):
        accessors.append({'bufferView': add(array.tobytes(), target_kind), 'componentType': component, 'count': len(array), 'type': kind,
                          **({'min': array.min(0).tolist(), 'max': array.max(0).tolist()} if limits else {})})
        return len(accessors) - 1

    def pixels(reference):
        image = doc['images'][doc['textures'][reference['index']]['source']]
        view = doc['bufferViews'][image['bufferView']]
        start = view.get('byteOffset', 0)
        return Image.open(io.BytesIO(blob[start:start + view['byteLength']])).convert('RGB')

    def picture(reference, light=None):
        """light: a glow to paint into the colour too, so that lit lamps show even where a map ignores the glow."""
        image, out = pixels(reference), io.BytesIO()
        if light:
            image = ImageChops.lighter(image, pixels(light).resize(image.size))
        image.resize((texture, texture), Image.LANCZOS).save(out, 'PNG', optimize=True)
        images.append({'mimeType': 'image/png', 'bufferView': add(out.getvalue())})
        textures.append({'sampler': 0, 'source': len(images) - 1})
        return {'index': len(textures) - 1}

    triangles = 0
    for index, group in sorted(parts.items()):
        first, order = 0, []
        for at, _, _, corners in group:
            order.append(corners.astype(np.uint32) + first)
            first += len(at)
        order = np.concatenate(order)
        triangles += len(order)
        small = first < 65536
        old = doc['materials'][index]
        has_picture = 'baseColorTexture' in old.get('pbrMetallicRoughness', {}) or 'emissiveTexture' in old
        attributes = {'POSITION': accessor(np.concatenate([g[0] for g in group]).astype('<f4'), 'VEC3', 5126, 34962, True),
                      'NORMAL': accessor(np.concatenate([g[1] for g in group]).astype('<f4'), 'VEC3', 5126, 34962)}
        if has_picture:
            attributes['TEXCOORD_0'] = accessor(np.concatenate([g[2] for g in group]).astype('<f4'), 'VEC2', 5126, 34962)
        primitives.append({'attributes': attributes, 'indices': accessor(order.reshape(-1, 1).astype('<u2' if small else '<u4'), 'SCALAR', 5123 if small else 5125, 34963), 'material': len(materials)})
        new = {k: v for k, v in old.items() if k != 'extensions'}
        new['pbrMetallicRoughness'] = dict(old.get('pbrMetallicRoughness', {}))
        if 'baseColorTexture' in new['pbrMetallicRoughness']:
            new['pbrMetallicRoughness']['baseColorTexture'] = picture(new['pbrMetallicRoughness']['baseColorTexture'], old.get('emissiveTexture'))
        if 'emissiveTexture' in new:
            new['emissiveTexture'] = picture(new['emissiveTexture'])
        materials.append(new)

    while len(body) % 4:
        body.append(0)
    out = {'asset': {'version': '2.0', 'generator': 'pack_car_models.py'}, 'scene': 0, 'scenes': [{'nodes': [0]}], 'nodes': [{'mesh': 0}], 'meshes': [{'primitives': primitives}],
           'materials': materials, 'accessors': accessors, 'bufferViews': views, 'buffers': [{'byteLength': len(body)}]}
    if images:
        out.update(images=images, textures=textures, samplers=[{'magFilter': 9729, 'minFilter': 9987, 'wrapS': 33071, 'wrapT': 33071}])
    text = json.dumps(out, separators=(',', ':')).encode()
    text += b' ' * (-len(text) % 4)
    with open(target, 'wb') as f:
        f.write(struct.pack('<4sII', b'glTF', 2, 28 + len(text) + len(body)) + struct.pack('<I4s', len(text), b'JSON') + text + struct.pack('<I4s', len(body), b'BIN\0') + body)
    size = np.concatenate([g[0] for group in parts.values() for g in group])
    print(f'{target}: {triangles} triangles in {len(primitives)} parts, {28 + len(text) + len(body)} bytes, from {size.min(0).round(2)} to {size.max(0).round(2)} m')


if __name__ == '__main__':
    options = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    options.add_argument('source')
    options.add_argument('target')
    options.add_argument('--texture', type=int, default=1024, help='width and height in pixels')
    chosen = options.parse_args()
    pack(chosen.source, chosen.target, chosen.texture)
