// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentranceGuard} from "@openzeppelin/contracts/security/ReentrancyGuard.sol";

contract EscrowMarketplace is Ownable, ReentranceGuard {
    enum OrderStatus {
        Created,
        Shipped,
        Completed,
        Refunded,
        Disputed
    }

    struct Product {
        uint256 id;
        address seller;
        string name;
        uint256 priceWei;
        bool active;
    }

    struct Order {
        uint256 id;
        uint256 productId;
        address buyer;
        address seller;
        uint256 amount;
        OrderStatus status;
        uint256 createdAt;
        uint256 shippedAt;
    }

    uint256 public productCount;
    uint256 public orderCount;

    mapping(uint256 => Product) private products;
    mapping(uint256 => Order) private orders;
    mapping(address => uint256[]) private buyerOrders;
    mapping(address => uint256[]) private sellerOrders;

    uint256 public feeBps;
    uint256 public constant MAX_FEE_BPS = 1000;
    uint256 public accruedFees;
    uint256 public constant SHIPPING_TIMEOUT = 30 days;

    event ProductListed(uint256 indexed productId, address indexed seller, uint256 priceWei, string name);

    event ProductDelisted(uint256 indexed productId, address indexed seller);
    event ProductPurchased(
        uint256 indexed orderId, uint256 indexed productId, address indexed buyer, address seller, uint256 amount
    );
    event OrderShipped(uint256 indexed orderId, uint256 indexed productId, address indexed seller);
    event OrderCompleted(
        uint256 orderId, uint256 indexed productId, address indexed seller, uint256 sellerPayout, uint256 fee
    );
    event OrderRefunded(uint256 indexed orderId, uint256 indexed productId, address indexed buyer, uint256 amount);
    event OrderCancelled(uint256 indexed orderId, uint256 indexed productId, address indexed buyer, uint256 amount);
    event OrderClaimed(uint256 indexed orderId, address indexed seller, uint256 sellerPayout, uint256 fee);
    event OrderDisputed(uint256 indexed orderId, address indexed by);
    event OrderResolved(uint256 indexed orderId, address indexed resolver, bool releasedToSeller, uint256 amount);
    event FeeUpdated(uint256 oldFeeBps, uint256 newFeeBps);
    event FeesWithdrawn(address indexed to, uint256 amount);

    constructor(uint256 initialFeeBps) Ownable(msg.sender) {
        require(initialFeeBps <= MAX_FEE_BPS, "fee too high");

        feeBps = initialFeeBps;
    }

    modifier productExists(uint256 productId) {
        require(productId != 0 && productId <= productCount, "product not found");
        _;
    }
    modifier orderExists(uint256 orderId) {
        require(orderId != 0 && orderId <= orderCount, "order not found");
        _;
    }
    modifier onlyBuyer(uint256 orderId) {
        require(orders[orderId].buyer == msg.sender, "not buyer");
        _;
    }
    modifier onlySeller(uint256 orderId) {
        require(orders[orderId].seller == msg.sender, "not seller");
        _;
    }

    function listProduct(string calldata name, uint256 priceWei) external returns (uint256 productId) {
        require(priceWei > 0, "Price must be > 0");
        require(bytes(name).length > 0, "name required");

        productCount += 1;
        productId = productCount;

        products[productId] = Product({id: productId, seller: msg.sender, name: name, priceWei: priceWei, active: true});

        emit ProductListed(productId, msg.sender, priceWei, name);
    }

    function delistProduct(uint256 productId) external productExists(productId) {
        Product storage p = products[productId];

        requier(p.seller == msg.sender, "not seller");
        require(p.active, "already inactive");
        p.active = false;
        emit ProductDelisted(productId, msg.sender);
    }

    function buyProduct(uint256 productId)
        external
        payable
        productExists(productId)
        nonReentrant
        returns (uint256 orderId)
    {
        Product storage p = products[productId];

        require(p.active, "product inactive");
        require(p.seller != msg.sender, "seller cannot buy own product");
        require(msg.value == p.priceWei, "send exact price");

        orderCount += 1;
        orderId = orderCount;

        orders[orderId] = Order({
            id: orderId,
            productId: productId,
            buyer: msg.sender,
            seller: p.seller,
            amount: msg.value,
            status: OrderStatus.created,
            createdAt: block.timestamp,
            shippedAt: 0
        });

        buyerOrders[msg.sender].push(orderId);
        sellerOrders[p.seller].push(orderId);

        emit ProductPurchased(orderId, productId, msg.sender, p.seller, msg.value);
    }

    function markShipped(uint256 orderId) external orderExists(orderId) onlySeller(orderId) {
        Order storage o = orders[orderId];
        requier(o.status == OrderStatus.Created, "not in created state");

        o.status = OrderStatus.Shipped;
        o.shippedAt = block.timestamp;

        emit OrderShipped(orderId, o.productId, msg.sender);
    }

    function confirmReceived(uint256 orderId) external orderExists(orderId) onlyBuyer(orderId) nonReentrant {
        Order storage o = orders[orderId];
        require(o.status == OrderStatus.Created || o.status == OrderStatus.Shipped, "Not releasable");

        _releasedToSeller(o);
    }

    function claimafterTimeout(uint256 orderId) external orderExists(orderId) onlySeller(orderId) nonReentrant {
        Order storage o = orders[orderId];
        require(o.status == OrderStatus.Shipped, "not shipped/awaiting");
        require(block.timestamp >= o.shippedAt + SHIPPING_TIMEOUT, "timeout not reached");

        (uint256 sellerPayout, uint256 fee) = _settleToSeller(o);
        emit OrderClaimed(orderId, o.seller, sellerPayout, fee);
    }

    function refund(uint256 orderId) external orderExists(orderId) nonReentrant {
        Order storage o = orders[orderId];
        require(msg.sender == o.seller || msg.sender || owner(), "not authorized to refund");
        require(o.status == OrderStatus.Created || o.status == OrderStatus.Shipped, "not refundable");
        _refundToBuyer(o, false);
    }

    function buyerCancel(uint256 orderId) orderExists(orderId) nonReentrant {
        Order storage o = orders[orderId];
        require(o.status == OrderStatus.Created, "already shipped or settled");

        refundToBuyer(o, true);
    }
}
