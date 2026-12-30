// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IERC20C {
    function transfer(address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
    function burn(uint256) external;
}

interface IRouterC {
    function factory() external view returns (address);
    function WETH() external view returns (address);
    function addLiquidityETH(address, uint256, uint256, uint256, address, uint256) external payable returns (uint256, uint256, uint256);
    function swapExactETHForTokensSupportingFeeOnTransferTokens(uint256, address[] calldata, address, uint256) external payable;
}

interface IFactoryC { function getPair(address, address) external view returns (address); }
interface IPairC {
    function getReserves() external view returns (uint112, uint112, uint32);
    function token0() external view returns (address);
    function totalSupply() external view returns (uint256);
    function mint(address) external returns (uint256);
}
interface IWETHC {
    function deposit() external payable;
    function transfer(address, uint256) external returns (bool);
}

/// @title Curva Enry: linear bonding-curve sale that pours part of every purchase into the Uniswap V2 pool in real time.
/// @notice Price P(s) = p0 + slope * s / 1e18 (wei per whole ENRY, s = ENRY sold in wei units).
/// liqBps of every payment is paired with ENRY at the pool price and the LP tokens are burned, so pool liquidity can only grow.
/// The injection only runs while the pool price is within `band` of the curve price or of the pool price at the previous injection,
/// so nobody can make the contract add liquidity at a manipulated price.
/// When the pool trades below the curve, part of the ETH first buys ENRY from the pool up to the curve price (never above),
/// so the pool price follows the curve; the ENRY bought joins the pairing reserve.
contract EnryCurve {
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 public constant MAX_BAND_BPS = 2000;
    uint256 public constant DUST = 1e12; // rounding leftovers too small to pair (0.000001 ETH)

    IERC20C public immutable token;
    IRouterC public immutable router;
    address public owner;
    address public treasury;
    uint256 public immutable p0;
    uint256 public immutable slope;
    uint256 public immutable cap;
    uint256 public immutable liqBps;
    uint256 public bandBps = 300;
    uint256 public maxBuyWei;

    uint256 public sold;
    uint256 public lpReserve;
    uint256 public pendingEth;
    uint256 public raised;
    uint256 public injectedEth;
    uint256 public injectedTokens;
    uint256 public lastPoolPrice;
    bool public open;
    bool public closed;
    uint256 public closedAt;
    uint256 public openAt; // buys are accepted only from this time (0 = as soon as the curve is open)
    bool private lock;

    event Bought(address indexed buyer, uint256 eth, uint256 tokens, uint256 price);
    event Injected(uint256 eth, uint256 tokens);
    event Aligned(uint256 eth, uint256 tokens);
    event Opened(uint256 cap, uint256 lpReserve);
    event Closed(uint256 unsold, bool burned);
    event OpenAtSet(uint256 openAt);

    modifier onlyOwner() { require(msg.sender == owner, "owner"); _; }
    modifier nonReentrant() { require(!lock, "reentrant"); lock = true; _; lock = false; }

    constructor(address token_, address router_, address treasury_, uint256 p0_, uint256 slope_, uint256 cap_, uint256 liqBps_) {
        require(token_ != address(0) && router_ != address(0) && treasury_ != address(0), "zero");
        require(p0_ > 0 && cap_ > 0 && liqBps_ <= 10000, "params");
        token = IERC20C(token_);
        router = IRouterC(router_);
        treasury = treasury_;
        p0 = p0_;
        slope = slope_;
        cap = cap_;
        liqBps = liqBps_;
        owner = msg.sender;
    }

    receive() external payable {}

    function price() public view returns (uint256) { return p0 + (slope * sold) / 1e18; }

    function _sqrt(uint256 x) internal pure returns (uint256 z) {
        if (x == 0) return 0;
        z = x;
        uint256 y = x / 2 + 1;
        while (y < z) { z = y; y = (x / y + y) / 2; }
    }

    /// Wei needed to buy `dt` ENRY when `s` are already sold (rounded up).
    function costOf(uint256 s, uint256 dt) public view returns (uint256) {
        uint256 num = p0 * dt * 1e18 + (slope * (2 * s * dt + dt * dt)) / 2;
        return (num + 1e36 - 1) / 1e36;
    }

    /// ENRY received for `eth` wei at the current point of the curve (capped at what is left).
    function quote(uint256 eth) public view returns (uint256 out) {
        if (slope == 0) out = (eth * 1e18) / p0;
        else {
            uint256 b = (1e18 * p0) / slope;
            uint256 bs = b + sold;
            uint256 x = _sqrt(bs * bs + (2e36 * eth) / slope) - b;
            out = x > sold ? x - sold : 0;
        }
        if (out > cap - sold) out = cap - sold;
        while (out > 0 && costOf(sold, out) > eth) out -= out / 1e6 + 1;
    }

    function setMaxBuy(uint256 w) external onlyOwner { maxBuyWei = w; }
    function setBand(uint256 b) external onlyOwner { require(b >= 100 && b <= MAX_BAND_BPS, "band"); bandBps = b; }
    function setTreasury(address t) external onlyOwner { require(t != address(0), "zero"); treasury = t; }
    function transferOwnership(address n) external onlyOwner { require(n != address(0), "zero"); owner = n; }

    /// Scheduled opening, enforced on-chain: settable only before the first sale.
    function setOpenAt(uint256 t) external onlyOwner {
        require(sold == 0 && !closed, "state");
        require(t == 0 || t > block.timestamp, "past");
        openAt = t;
        emit OpenAtSet(t);
    }

    /// Starts the sale; the contract must already hold `cap` ENRY for sale plus the ENRY reserved for pairing.
    function start() external onlyOwner {
        require(!open && !closed, "state");
        uint256 bal = token.balanceOf(address(this));
        require(bal > cap, "fund the curve first");
        lpReserve = bal - cap;
        open = true;
        emit Opened(cap, lpReserve);
    }

    function buy(uint256 minOut) external payable nonReentrant {
        require(open, "closed");
        require(block.timestamp >= openAt, "not open yet");
        require(maxBuyWei == 0 || msg.value <= maxBuyWei, "max buy");
        uint256 out = quote(msg.value);
        require(out > 0 && out >= minOut, "slippage");
        uint256 cost = costOf(sold, out);
        uint256 p = price();
        sold += out;
        raised += cost;
        uint256 liq = (cost * liqBps) / 10000;
        pendingEth += liq;
        require(token.transfer(msg.sender, out), "transfer");
        _send(treasury, cost - liq);
        if (msg.value > cost) _send(msg.sender, msg.value - cost);
        emit Bought(msg.sender, cost, out, p);
        _inject();
        if (sold == cap) open = false;
    }

    function inject() external nonReentrant { _inject(); }

    function poolState() public view returns (address pair, uint256 rTok, uint256 rEth) {
        pair = IFactoryC(router.factory()).getPair(address(token), router.WETH());
        if (pair == address(0)) return (pair, 0, 0);
        (uint112 a, uint112 b, ) = IPairC(pair).getReserves();
        (rTok, rEth) = IPairC(pair).token0() == address(token) ? (uint256(a), uint256(b)) : (uint256(b), uint256(a));
    }

    /// True when `a` is within the band around reference price `ref`.
    function _near(uint256 a, uint256 ref) internal view returns (bool) {
        return ref > 0 && a * 10000 >= ref * (10000 - bandBps) && a * 10000 <= ref * (10000 + bandBps);
    }

    function _inject() internal {
        if (pendingEth == 0 || lpReserve == 0) return;
        address pair = IFactoryC(router.factory()).getPair(address(token), router.WETH());
        // A pair with no LP yet can hold donated dust that makes the router revert: seed it directly.
        if (pair != address(0) && IPairC(pair).totalSupply() == 0) _seed(pair);
        else _addViaRouter();
    }

    function _seed(address pair) internal {
        uint256 p = price();
        uint256 eth = pendingEth;
        uint256 tok = (eth * 1e18) / p;
        if (tok > lpReserve) { eth = (eth * lpReserve) / tok; tok = lpReserve; }
        if (tok == 0 || eth == 0) return;
        uint256 g = gasleft();
        try this.seedPool(pair, eth, tok) {
            lpReserve -= tok;
            pendingEth -= eth;
            injectedEth += eth;
            injectedTokens += tok;
            (, uint256 nt, uint256 ne) = poolState();
            lastPoolPrice = (ne * 1e18) / nt;
            emit Injected(eth, tok);
        } catch {
            _gasGuard(g);
        }
    }

    /// Only callable by this contract, so that a failure rolls back as a whole and never blocks a buy.
    function seedPool(address pair, uint256 eth, uint256 tok) external {
        require(msg.sender == address(this), "self");
        IWETHC weth = IWETHC(router.WETH());
        weth.deposit{value: eth}();
        require(weth.transfer(pair, eth), "weth");
        require(token.transfer(pair, tok), "token");
        IPairC(pair).mint(DEAD);
    }

    function _addViaRouter() internal {
        (, uint256 rTok, uint256 rEth) = poolState();
        uint256 p = price();
        if (rTok > 0 && rEth > 0) {
            uint256 poolP = (rEth * 1e18) / rTok;
            if (!_near(poolP, p) && !_near(poolP, lastPoolPrice)) return;
            if (poolP * 10000 < p * 9950) {
                _align(rTok, rEth, p);
                (, rTok, rEth) = poolState();
            }
        }
        uint256 eth = pendingEth;
        uint256 tok = rTok == 0 || rEth == 0 ? (eth * 1e18) / p : (eth * rTok) / rEth;
        if (tok > lpReserve) { eth = (eth * lpReserve) / tok; tok = lpReserve; }
        if (tok == 0 || eth == 0) return;
        token.approve(address(router), tok);
        uint256 tb = token.balanceOf(address(this));
        uint256 eb = address(this).balance;
        uint256 g = gasleft();
        try router.addLiquidityETH{value: eth}(address(token), tok, (tok * 98) / 100, (eth * 98) / 100, DEAD, block.timestamp) {
            uint256 usedT = tb - token.balanceOf(address(this));
            uint256 usedE = eb - address(this).balance;
            lpReserve -= usedT;
            pendingEth -= usedE;
            injectedEth += usedE;
            injectedTokens += usedT;
            (, uint256 nt, uint256 ne) = poolState();
            lastPoolPrice = (ne * 1e18) / nt;
            emit Injected(usedE, usedT);
        } catch {
            _gasGuard(g);
        }
        token.approve(address(router), 0);
    }

    /// Buys ENRY from the pool with pending ETH until the pool price reaches the curve price `p` (constant-product, 0.3% fee).
    function _align(uint256 rTok, uint256 rEth, uint256 p) internal {
        uint256 target = _sqrt((rTok * rEth / 1e18) * p);
        if (target <= rEth) return;
        uint256 ethIn = ((target - rEth) * 1000) / 997;
        if (ethIn > pendingEth) ethIn = pendingEth;
        uint256 outMin = (((ethIn * 997) * rTok) / (rEth * 1000 + ethIn * 997) * 98) / 100;
        address[] memory path = new address[](2);
        path[0] = router.WETH();
        path[1] = address(token);
        uint256 tb = token.balanceOf(address(this));
        uint256 g = gasleft();
        try router.swapExactETHForTokensSupportingFeeOnTransferTokens{value: ethIn}(outMin, path, address(this), block.timestamp) {
            uint256 got = token.balanceOf(address(this)) - tb;
            pendingEth -= ethIn;
            injectedEth += ethIn;
            lpReserve += got;
            emit Aligned(ethIn, got);
        } catch {
            _gasGuard(g);
        }
    }

    /// Reverts when a caught failure was an out-of-gas, so wallets estimating gas include the injection instead of skipping it.
    function _gasGuard(uint256 g) internal view {
        require(gasleft() > g / 63, "gas");
    }

    /// Ends the sale. Unsold ENRY is burned or returned; ETH still waiting is paired later by anyone via inject().
    function close(bool burnUnsold) external onlyOwner nonReentrant {
        require(!closed, "closed");
        open = false;
        closed = true;
        closedAt = block.timestamp;
        uint256 unsold = cap - sold;
        if (unsold > 0) {
            if (burnUnsold) token.burn(unsold);
            else require(token.transfer(owner, unsold), "transfer");
        }
        _inject();
        emit Closed(unsold, burnUnsold);
    }

    /// After closing, ENRY left in the pairing reserve once all ETH is paired can be burned or returned.
    function releaseReserve(bool burnIt) external onlyOwner nonReentrant {
        require(closed && pendingEth <= DUST, "pending");
        _send(treasury, pendingEth);
        pendingEth = 0;
        uint256 r = lpReserve;
        lpReserve = 0;
        if (r == 0) return;
        if (burnIt) token.burn(r);
        else require(token.transfer(owner, r), "transfer");
    }

    /// Safety valve: 30 days after closing, ETH that could never be paired goes to the treasury.
    function flushPending() external onlyOwner nonReentrant {
        require(closed && block.timestamp >= closedAt + 30 days, "wait 30 days");
        uint256 e = pendingEth;
        pendingEth = 0;
        _send(treasury, e);
    }

    function stats() external view returns (uint256, uint256, uint256, uint256, uint256, uint256, uint256, bool, bool) {
        return (price(), sold, cap, raised, pendingEth, injectedEth, lpReserve, open, closed);
    }

    function _send(address to, uint256 v) internal {
        if (v == 0) return;
        (bool ok, ) = to.call{value: v}("");
        require(ok, "eth");
    }
}
