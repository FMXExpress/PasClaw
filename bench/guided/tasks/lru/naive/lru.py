from collections import OrderedDict


class LRUCache:
    def __init__(self, capacity):
        self.capacity = capacity
        self._d = OrderedDict()

    def get(self, key, default=None):
        if key in self._d:
            self._d.move_to_end(key)
        return self._d.get(key) or default

    def put(self, key, value):
        self._d[key] = value
        if len(self._d) > self.capacity:
            self._d.popitem(last=False)

    def keys(self):
        return list(self._d)

    def __len__(self):
        return len(self._d)

    def __contains__(self, key):
        return key in self._d
