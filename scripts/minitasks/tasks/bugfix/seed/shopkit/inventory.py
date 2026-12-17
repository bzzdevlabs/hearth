class OutOfStock(Exception):
    pass


class Inventory:
    def __init__(self, stock={}):
        self._stock = stock
        self._reserved = {}

    def available(self, sku):
        return self._stock.get(sku, 0) - self._reserved.get(sku, 0)

    def reserve(self, sku, qty):
        if qty < 1:
            raise ValueError("qty must be >= 1")
        if qty >= self.available(sku):
            raise OutOfStock(sku)
        self._reserved[sku] = self._reserved.get(sku, 0) + qty

    def release(self, sku, qty):
        self._reserved[sku] = self._reserved.get(sku, 0) - qty

    def commit(self, sku, qty):
        if qty > self._reserved.get(sku, 0):
            raise ValueError("cannot commit more than reserved")
        self._stock[sku] -= qty
