// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// Master registry v2 (deployed behind EnryProxy, upgradeable by its owner).
/// Holds the fee wallet, the platform fee (1%-3%, default 3%), the swap fee and the privileged (fee-exempt) wallets.
contract EnryFeeRegistry {
    address public owner;
    address public feeRecipient;
    uint256 public tokenFeeBps;
    uint256 public swapFeeBps;
    mapping(address => bool) public isFeeExempt;
    bool private initialized;
    uint256 public constant MIN_TOKEN_FEE_BPS = 100;
    uint256 public constant MAX_TOKEN_FEE_BPS = 300;
    uint256 public constant MAX_SWAP_FEE_BPS = 300;

    event FeeRecipientUpdated(address indexed previous, address indexed current);
    event OwnershipTransferred(address indexed previous, address indexed current);
    event FeesUpdated(uint256 tokenFeeBps, uint256 swapFeeBps);
    event FeeExemptUpdated(address indexed account, bool exempt);

    modifier onlyOwner() {
        require(msg.sender == owner, "not owner");
        _;
    }

    constructor() {
        initialized = true;
    }

    function version() external pure returns (string memory) {
        return "2.2.0";
    }

    function initialize(address o, address recipient) external {
        require(!initialized, "initialized");
        require(o != address(0) && recipient != address(0), "zero");
        initialized = true;
        owner = o;
        feeRecipient = recipient;
        tokenFeeBps = MAX_TOKEN_FEE_BPS;
        swapFeeBps = 100;
        emit OwnershipTransferred(address(0), o);
        emit FeeRecipientUpdated(address(0), recipient);
        emit FeesUpdated(MAX_TOKEN_FEE_BPS, 100);
    }

    /// v2.2: two calls with the same wallet: the first schedules, the second (after 48h) applies.
    function setFeeRecipient(address recipient) external onlyOwner {
        require(recipient != address(0), "zero");
        if (recipient != pendingFeeRecipient || feeRecipientEta == 0) {
            pendingFeeRecipient = recipient;
            feeRecipientEta = block.timestamp + CHANGE_DELAY;
            emit FeeRecipientScheduled(recipient, feeRecipientEta);
            return;
        }
        require(block.timestamp >= feeRecipientEta, "timelock 48h");
        emit FeeRecipientUpdated(feeRecipient, recipient);
        feeRecipient = recipient;
        pendingFeeRecipient = address(0);
        feeRecipientEta = 0;
    }

    function cancelFeeRecipient() external onlyOwner {
        pendingFeeRecipient = address(0);
        feeRecipientEta = 0;
        emit FeeRecipientScheduled(address(0), 0);
    }

    function setFees(uint256 tokenBps, uint256 swapBps) external onlyOwner {
        require(tokenBps >= MIN_TOKEN_FEE_BPS && tokenBps <= MAX_TOKEN_FEE_BPS, "token fee 1-3%");
        require(swapBps <= MAX_SWAP_FEE_BPS, "swap fee max 3%");
        tokenFeeBps = tokenBps;
        swapFeeBps = swapBps;
        emit FeesUpdated(tokenBps, swapBps);
    }

    function setFeeExempt(address[] calldata list, bool v) external onlyOwner {
        for (uint256 i = 0; i < list.length; i++) {
            isFeeExempt[list[i]] = v;
            emit FeeExemptUpdated(list[i], v);
        }
    }

    function transferOwnership(address newOwner) external onlyOwner {
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    function acceptOwnership() external {
        require(msg.sender == pendingOwner && msg.sender != address(0), "not pending owner");
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }

    // v2.1: fee discount for holders of the ecosystem token (ENRY); appended storage keeps proxy layout safe.
    address public discountToken;
    uint256 public tier1Min;
    uint256 public tier1Bps;
    uint256 public tier2Min;
    uint256 public tier2Bps;
    uint256 public constant MAX_DISCOUNT_BPS = 5000;

    event DiscountUpdated(address token, uint256 tier1Min, uint256 tier1Bps, uint256 tier2Min, uint256 tier2Bps);

    function setDiscount(address t, uint256 m1, uint256 b1, uint256 m2, uint256 b2) external onlyOwner {
        require(b1 <= MAX_DISCOUNT_BPS && b2 <= MAX_DISCOUNT_BPS, "discount max 50%");
        require(m2 >= m1, "tiers");
        discountToken = t;
        (tier1Min, tier1Bps, tier2Min, tier2Bps) = (m1, b1, m2, b2);
        emit DiscountUpdated(t, m1, b1, m2, b2);
    }

    function discountBps(address a) public view returns (uint256) {
        if (discountToken == address(0) || a == address(0)) return 0;
        (bool ok, bytes memory d) = discountToken.staticcall(abi.encodeWithSelector(IERC20Min.balanceOf.selector, a));
        if (!ok || d.length != 32) return 0;
        uint256 bal = abi.decode(d, (uint256));
        if (tier2Min > 0 && bal >= tier2Min) return tier2Bps;
        if (tier1Min > 0 && bal >= tier1Min) return tier1Bps;
        return 0;
    }

    function tokenFeeFor(address a, address b) external view returns (uint256) {
        uint256 da = discountBps(a);
        uint256 db = discountBps(b);
        return (tokenFeeBps * (10000 - (da > db ? da : db))) / 10000;
    }

    function swapFeeFor(address a) external view returns (uint256) {
        return (swapFeeBps * (10000 - discountBps(a))) / 10000;
    }

    // v2.2: appended storage (proxy-safe): two-step ownership and 48h delay on the fee wallet.
    uint256 public constant CHANGE_DELAY = 48 hours;
    address public pendingOwner;
    address public pendingFeeRecipient;
    uint256 public feeRecipientEta;

    event OwnershipTransferStarted(address indexed previous, address indexed next);
    event FeeRecipientScheduled(address indexed recipient, uint256 eta);
}

/// Minimal EIP-1967 proxy: the admin can upgrade the logic without changing the address used by tokens.
contract EnryProxy {
    bytes32 private constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    bytes32 private constant ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;

    event Upgraded(address indexed implementation);
    event AdminChanged(address previousAdmin, address newAdmin);

    constructor(address impl, address admin_, bytes memory data) {
        require(impl.code.length > 0 && admin_ != address(0), "proxy");
        _store(IMPL_SLOT, impl);
        _store(ADMIN_SLOT, admin_);
        emit Upgraded(impl);
        emit AdminChanged(address(0), admin_);
        if (data.length > 0) {
            (bool ok, ) = impl.delegatecall(data);
            require(ok, "init");
        }
    }

    function proxyImplementation() external view returns (address a) {
        bytes32 s = IMPL_SLOT;
        assembly { a := sload(s) }
    }

    function proxyAdmin() public view returns (address a) {
        bytes32 s = ADMIN_SLOT;
        assembly { a := sload(s) }
    }

    function upgradeTo(address impl) external {
        require(msg.sender == proxyAdmin(), "not admin");
        require(impl.code.length > 0, "impl");
        _store(IMPL_SLOT, impl);
        emit Upgraded(impl);
    }

    function changeProxyAdmin(address a) external {
        require(msg.sender == proxyAdmin() && a != address(0), "not admin");
        emit AdminChanged(msg.sender, a);
        _store(ADMIN_SLOT, a);
    }

    function _store(bytes32 slot, address v) private {
        assembly { sstore(slot, v) }
    }

    fallback() external payable {
        _delegate();
    }

    receive() external payable {
        _delegate();
    }

    function _delegate() private {
        bytes32 s = IMPL_SLOT;
        assembly {
            let impl := sload(s)
            calldatacopy(0, 0, calldatasize())
            let ok := delegatecall(gas(), impl, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            switch ok
            case 0 { revert(0, returndatasize()) }
            default { return(0, returndatasize()) }
        }
    }
}

interface IEnryFeeRegistry {
    function feeRecipient() external view returns (address);
    function tokenFeeBps() external view returns (uint256);
    function swapFeeBps() external view returns (uint256);
    function isFeeExempt(address a) external view returns (bool);
}

/// Shared fee rules: platform fee always clamped to 1%-3% (0 only for privileged wallets), swap/market fee max 3%.
library EnryFees {
    // Holder-discounted fee from registry v2.1+, falling back to the flat fee on older registries.
    function _for(IEnryFeeRegistry r, bytes memory call, uint256 flat) private view returns (uint256) {
        (bool ok, bytes memory d) = address(r).staticcall(call);
        return ok && d.length == 32 ? abi.decode(d, (uint256)) : flat;
    }

    function platform(IEnryFeeRegistry r, address a, address b) internal view returns (uint256) {
        if (r.isFeeExempt(a) || r.isFeeExempt(b)) return 0;
        uint256 f = _for(r, abi.encodeWithSignature("tokenFeeFor(address,address)", a, b), r.tokenFeeBps());
        return f < 100 ? 100 : (f > 300 ? 300 : f);
    }

    function swap(IEnryFeeRegistry r, address a) internal view returns (uint256) {
        if (r.isFeeExempt(a)) return 0;
        uint256 f = _for(r, abi.encodeWithSignature("swapFeeFor(address)", a), r.swapFeeBps());
        return f > 300 ? 300 : f;
    }
}

/// Enrycoin (ENRY) v1: upgradeable ecosystem utility token (behind EnryProxy, EIP-1967). Fixed supply, no mint.
/// DEX pair trades pay a platform fee (max 1%). The owner can also enable taxes up to 10% on buy, sell and transfer (24h delay). EIP-2612 permit,
/// delegable votes with history (for the Fondo Patrimonio Italia), emergency pause, 24h anti-sniper launch guard.
contract EnryUtilityToken {
    string public constant name = "Enrycoin";
    string public constant symbol = "ENRY";
    uint8 public constant decimals = 18;
    uint256 public constant MAX_TRADE_FEE_BPS = 100;
    uint256 public constant LAUNCH_GUARD = 1 days;
    bytes32 public constant PERMIT_TYPEHASH = keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    struct Checkpoint {
        uint64 fromBlock;
        uint192 votes;
    }

    bool private initialized;
    IEnryFeeRegistry public registry;
    uint256 public totalSupply;
    address public owner;
    address public guardian;
    bool public paused;
    uint256 public tradeFeeBps;
    uint256 public maxBuyBps;
    uint256 public tradingStart;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => bool) public isPair;
    mapping(address => uint256) public nonces;
    mapping(address => address) public delegates;
    mapping(address => Checkpoint[]) private _checkpoints;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event PairSet(address indexed pair, bool v);
    event TradeFeeSet(uint256 bps);
    event TradingEnabled(uint256 at);
    event Paused(bool on);
    event GuardianSet(address g);
    event DelegateChanged(address indexed delegator, address indexed from, address indexed to);
    event OwnershipTransferred(address indexed previous, address indexed current);

    modifier onlyOwner() {
        require(msg.sender == owner, "not owner");
        _;
    }

    constructor() {
        initialized = true;
    }

    function initialize(address reg, address to, uint256 supply, address owner_) external {
        require(!initialized, "initialized");
        require(reg != address(0) && to != address(0) && owner_ != address(0), "zero");
        initialized = true;
        registry = IEnryFeeRegistry(reg);
        owner = owner_;
        guardian = owner_;
        tradeFeeBps = 50;
        maxBuyBps = 50;
        totalSupply = supply;
        balanceOf[to] = supply;
        _syncDiv(to);
        emit Transfer(address(0), to, supply);
        emit OwnershipTransferred(address(0), owner_);
    }

    function version() external pure returns (string memory) {
        return "1.5.0";
    }

    // ---- ERC-20 ----
    function approve(address s, uint256 v) external returns (bool) {
        allowance[msg.sender][s] = v;
        emit Approval(msg.sender, s, v);
        return true;
    }

    function transfer(address to, uint256 v) external returns (bool) {
        _transfer(msg.sender, to, v);
        return true;
    }

    function transferFrom(address from, address to, uint256 v) external returns (bool) {
        _spend(from, v);
        _transfer(from, to, v);
        return true;
    }

    function burn(uint256 v) external {
        _burn(msg.sender, v);
    }

    function burnFrom(address from, uint256 v) external {
        _spend(from, v);
        _burn(from, v);
    }

    // ---- EIP-2612 ----
    function DOMAIN_SEPARATOR() public view returns (bytes32) {
        return keccak256(abi.encode(keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256(bytes(name)), keccak256(bytes("1")), block.chainid, address(this)));
    }

    function permit(address o, address s, uint256 v, uint256 deadline, uint8 pv, bytes32 r, bytes32 ps) external {
        require(block.timestamp <= deadline, "expired");
        require(uint256(ps) <= 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0, "signature");
        require(uint256(ps) <= 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0, "signature");
        bytes32 h = keccak256(abi.encode(PERMIT_TYPEHASH, o, s, v, nonces[o]++, deadline));
        address a = ecrecover(keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR(), h)), pv, r, ps);
        require(a != address(0) && a == o, "signature");
        allowance[o][s] = v;
        emit Approval(o, s, v);
    }

    // ---- votes ----
    function delegate(address to) external {
        address old = delegates[msg.sender];
        delegates[msg.sender] = to;
        emit DelegateChanged(msg.sender, old, to);
        _moveVotes(old, to, balanceOf[msg.sender]);
    }

    function getVotes(address a) external view returns (uint256) {
        uint256 n = _checkpoints[a].length;
        return n == 0 ? 0 : _checkpoints[a][n - 1].votes;
    }

    function getPastVotes(address a, uint256 blockNumber) external view returns (uint256) {
        require(blockNumber < block.number, "future");
        Checkpoint[] storage c = _checkpoints[a];
        uint256 lo = 0;
        uint256 hi = c.length;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (c[mid].fromBlock > blockNumber) hi = mid;
            else lo = mid + 1;
        }
        return lo == 0 ? 0 : c[lo - 1].votes;
    }

    // ---- admin ----
    function setPair(address p, bool v) external onlyOwner {
        isPair[p] = v;
        _syncDiv(p);
        emit PairSet(p, v);
    }

    function setTradeFee(uint256 bps) external onlyOwner {
        require(bps <= MAX_TRADE_FEE_BPS, "fee max 1%");
        tradeFeeBps = bps;
        emit TradeFeeSet(bps);
    }

    function enableTrading() external onlyOwner {
        require(tradingStart == 0, "already");
        tradingStart = block.timestamp;
        emit TradingEnabled(block.timestamp);
    }

    function setGuardian(address g) external onlyOwner {
        guardian = g;
        emit GuardianSet(g);
    }

    function pause() external {
        require(msg.sender == guardian || msg.sender == owner, "not guardian");
        paused = true;
        emit Paused(true);
    }

    function unpause() external onlyOwner {
        paused = false;
        emit Paused(false);
    }

    function transferOwnership(address n) external onlyOwner {
        pendingOwner = n;
        emit OwnershipTransferStarted(owner, n);
    }

    function acceptOwnership() external {
        require(msg.sender == pendingOwner && msg.sender != address(0), "not pending owner");
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }

    function tradeFeeFor(address from, address to) public view returns (uint256) {
        if (!(isPair[from] || isPair[to]) || registry.isFeeExempt(from) || registry.isFeeExempt(to)) return 0;
        return tradeFeeBps;
    }

    // ---- internals ----
    function _spend(address from, uint256 v) internal {
        uint256 a = allowance[from][msg.sender];
        if (a != type(uint256).max) {
            require(a >= v, "allowance");
            allowance[from][msg.sender] = a - v;
        }
    }

    function _burn(address from, uint256 v) internal {
        require(balanceOf[from] >= v, "balance");
        balanceOf[from] -= v;
        totalSupply -= v;
        _moveVotes(delegates[from], address(0), v);
        _syncDiv(from);
        emit Transfer(from, address(0), v);
    }

    function _transfer(address from, address to, uint256 v) internal {
        require(!paused, "paused");
        require(to != address(0), "zero");
        require(balanceOf[from] >= v, "balance");
        if (from == address(this)) {
            _mv(from, to, v);
            return;
        }
        if (isPair[from] || isPair[to]) {
            require(tradingStart != 0 || from == owner || to == owner, "trading closed");
            if (isPair[from] && to != owner && block.timestamp < tradingStart + LAUNCH_GUARD) {
                require(v <= (totalSupply * maxBuyBps) / 10000, "launch guard");
            }
        }
        if (isPair[to] && !inSwap && router != address(0) && swapThreshold > 0 && tokensForLiquidity + tokensForDividends >= swapThreshold) _swapBack();
        uint256 fee = (v * tradeFeeFor(from, to)) / 10000;
        bool free = inSwap || isTaxExempt[from] || isTaxExempt[to] || from == owner || to == owner;
        uint256 tax = free ? 0 : (v * taxes[isPair[from] ? 0 : (isPair[to] ? 1 : 2)]) / 10000;
        if (fee > 0) _mv(from, registry.feeRecipient(), fee);
        if (tax > 0) _takeTax(from, tax);
        _mv(from, to, v - fee - tax);
    }

    function _mv(address from, address to, uint256 v) internal {
        if (v == 0) return;
        balanceOf[from] -= v;
        balanceOf[to] += v;
        emit Transfer(from, to, v);
        _moveVotes(delegates[from], delegates[to], v);
        _syncDiv(from);
        _syncDiv(to);
    }

    function _moveVotes(address src, address dst, uint256 amt) internal {
        if (src == dst || amt == 0) return;
        if (src != address(0)) _write(src, false, amt);
        if (dst != address(0)) _write(dst, true, amt);
    }

    function _write(address a, bool add, uint256 amt) internal {
        Checkpoint[] storage c = _checkpoints[a];
        uint256 n = c.length;
        uint256 old = n == 0 ? 0 : c[n - 1].votes;
        uint256 nv = add ? old + amt : old - amt;
        if (n > 0 && c[n - 1].fromBlock == block.number) c[n - 1].votes = uint192(nv);
        else c.push(Checkpoint(uint64(block.number), uint192(nv)));
    }

    // v1.1: appended storage (proxy-safe).
    address public pendingOwner;
    event OwnershipTransferStarted(address indexed previous, address indexed next);

    // v1.2: recover tokens (including ENRY) sent to this contract by mistake. No new storage.
    event Recovered(address indexed token, address indexed to, uint256 amount);

    function recoverToken(address token, address to, uint256 amount) external onlyOwner {
        require(to != address(0) && amount > 0 && !inSwap, "params");
        if (token == address(this)) {
            require(amount + tokensForLiquidity + tokensForDividends <= balanceOf[address(this)], "reserved");
            _transfer(address(this), to, amount);
        } else if (token == address(0)) {
            require(amount + (rewardToken == address(0) ? dividendsOwed : 0) <= address(this).balance, "reserved");
            (bool ok, ) = payable(to).call{value: amount}("");
            require(ok, "send");
        } else {
            if (token == rewardToken) require(amount + dividendsOwed <= _bal(token), "reserved");
            _safeTransfer(token, to, amount);
        }
        emit Recovered(token, to, amount);
    }

    // v1.3: appended storage (proxy-safe). Admin-configurable taxes (each max 10%) split into marketing, burn,
    // auto-liquidity and holder dividends (native coin or a chosen token). Every config change waits 24h, all off by default.
    uint256 public constant MAX_TAX_BPS = 1000;
    uint256 public constant CONFIG_DELAY = 24 hours;
    uint256 public constant CONFIG_GRACE = 14 days;
    uint256 private constant MAG = 2 ** 128;
    address public constant DEAD = address(0x000000000000000000000000000000000000dEaD);
    uint16[3] public taxes;
    uint16[4] public split;
    address public marketingWallet;
    address public router;
    address public rewardToken;
    bool public lpBurn;
    uint256 public swapThreshold;
    uint256 public tokensForLiquidity;
    uint256 public tokensForDividends;
    bool private inSwap;
    mapping(address => bool) public isTaxExempt;
    mapping(address => bool) public dividendExcluded;
    mapping(bytes32 => uint256) public queuedAt;
    uint256 public magnifiedPerShare;
    uint256 public totalShares;
    mapping(address => uint256) public shares;
    mapping(address => int256) private corrections;
    mapping(address => uint256) public withdrawnDividends;
    uint256 public totalDividends;
    uint256 public dividendsOwed;
    bool private claiming;
    bool public divTracking; // on from the first config with dividends: holders' shares are tracked from then on

    event ChangeQueued(bytes32 indexed id, bytes data, uint256 readyAt);
    event TaxConfigSet(uint16[3] taxes, uint16[4] split, address marketing, address router, address reward, bool lpBurn, uint256 threshold);
    event TaxExemptSet(address indexed a, bool v);
    event DividendExcludedSet(address indexed a, bool v);
    event TaxTaken(address indexed payer, uint256 marketing, uint256 burned, uint256 liquidity, uint256 dividends);
    event SwapBack(uint256 tokensSwapped, uint256 liquidityTokens, uint256 liquidityEth, uint256 dividends);
    event DividendsDistributed(uint256 amount);
    event DividendClaimed(address indexed account, uint256 amount);

    receive() external payable {}

    // First call queues (24h), the identical call after 24h (within 14 days) applies.
    function _delayed() internal returns (bool) {
        bytes32 id = keccak256(msg.data);
        uint256 t = queuedAt[id];
        if (t == 0 || block.timestamp > t + CONFIG_GRACE) {
            queuedAt[id] = block.timestamp + CONFIG_DELAY;
            emit ChangeQueued(id, msg.data, block.timestamp + CONFIG_DELAY);
            return false;
        }
        require(block.timestamp >= t, "timelock 24h");
        delete queuedAt[id];
        return true;
    }

    function cancelChange(bytes32 id) external onlyOwner {
        delete queuedAt[id];
    }

    function setTaxConfig(uint16[3] calldata t, uint16[4] calldata s, address marketing, address router_, address reward, bool lpBurn_, uint256 threshold)
        external onlyOwner
    {
        require(t[0] <= MAX_TAX_BPS && t[1] <= MAX_TAX_BPS && t[2] <= MAX_TAX_BPS, "tax cap 10%");
        require(uint256(s[0]) + s[1] + s[2] + s[3] == 10000, "split");
        require(router_ != address(0) || uint256(s[2]) + s[3] == 0, "router");
        require(marketing != address(0) || s[0] == 0 || (t[0] | t[1] | t[2]) == 0, "marketing");
        require(threshold <= totalSupply / 100, "threshold");
        require(reward == rewardToken || totalDividends == 0, "reward fixed after first payout");
        if (!_delayed()) return;
        if (router != address(0)) allowance[address(this)][router] = 0;
        if (router_ != address(0)) {
            require(reward != IV2Router(router_).WETH(), "reward: use native");
            allowance[address(this)][router_] = type(uint256).max;
            dividendExcluded[router_] = true;
            _syncDiv(router_);
        }
        taxes = t;
        split = s;
        if (s[3] > 0) divTracking = true;
        marketingWallet = marketing;
        router = router_;
        rewardToken = reward;
        lpBurn = lpBurn_;
        swapThreshold = threshold;
        emit TaxConfigSet(t, s, marketing, router_, reward, lpBurn_, threshold);
    }

    function setTaxExempt(address a, bool v) external onlyOwner {
        if (!_delayed()) return;
        isTaxExempt[a] = v;
        emit TaxExemptSet(a, v);
    }

    function setDividendExcluded(address a, bool v) external onlyOwner {
        if (!_delayed()) return;
        dividendExcluded[a] = v;
        _syncDiv(a);
        emit DividendExcludedSet(a, v);
    }

    function swapBack() external onlyOwner {
        require(router != address(0) && !inSwap, "swap");
        _swapBack();
    }

    /// Registers holders that have not moved tokens since v1.3 (anyone can call; only sets shares = balance).
    function syncDividends(address[] calldata list) external {
        for (uint256 i; i < list.length; i++) _syncDiv(list[i]);
    }

    function getTaxConfig() external view returns (uint16[3] memory, uint16[4] memory, address, address, address, bool, uint256) {
        return (taxes, split, marketingWallet, router, rewardToken, lpBurn, swapThreshold);
    }

    function pendingDividend(address a) public view returns (uint256) {
        int256 acc = int256(magnifiedPerShare * shares[a]) + corrections[a];
        uint256 total = acc > 0 ? uint256(acc) / MAG : 0;
        uint256 w = withdrawnDividends[a];
        return total > w ? total - w : 0;
    }

    function claimDividend() external {
        require(!claiming, "reentrant");
        claiming = true;
        uint256 amt = pendingDividend(msg.sender);
        require(amt > 0, "nothing");
        withdrawnDividends[msg.sender] += amt;
        dividendsOwed -= amt;
        if (rewardToken == address(0)) {
            (bool ok, ) = payable(msg.sender).call{value: amt}("");
            require(ok, "send");
        } else {
            _safeTransfer(rewardToken, msg.sender, amt);
        }
        claiming = false;
        emit DividendClaimed(msg.sender, amt);
    }

    function _syncDiv(address a) internal {
        if (!divTracking) return;
        uint256 ns = (dividendExcluded[a] || isPair[a] || a == address(this) || a == DEAD || a == address(0)) ? 0 : balanceOf[a];
        uint256 os = shares[a];
        if (ns == os) return;
        if (ns > os) {
            corrections[a] -= int256(magnifiedPerShare * (ns - os));
            totalShares += ns - os;
        } else {
            corrections[a] += int256(magnifiedPerShare * (os - ns));
            totalShares -= os - ns;
        }
        shares[a] = ns;
    }

    function _bal(address token) internal view returns (uint256) {
        (bool ok, bytes memory d) = token.staticcall(abi.encodeWithSelector(IERC20Min.balanceOf.selector, address(this)));
        return ok && d.length == 32 ? abi.decode(d, (uint256)) : 0;
    }

    function _safeTransfer(address token, address to, uint256 amount) internal {
        (bool ok, bytes memory d) = token.call(abi.encodeWithSelector(IERC20Min.transfer.selector, to, amount));
        require(ok && (d.length == 0 || abi.decode(d, (bool))), "transfer");
    }

    function _takeTax(address from, uint256 tax) internal {
        uint256 b = (tax * split[1]) / 10000;
        uint256 l = (tax * split[2]) / 10000;
        uint256 d = (tax * split[3]) / 10000;
        uint256 m = tax - b - l - d;
        _mv(from, marketingWallet == address(0) ? owner : marketingWallet, m);
        if (b > 0) _burn(from, b);
        if (l + d > 0) {
            _mv(from, address(this), l + d);
            tokensForLiquidity += l;
            tokensForDividends += d;
        }
        emit TaxTaken(from, m, b, l, d);
    }

    function _swapTokens(uint256 amount, address out) internal returns (bool) {
        address weth = IV2Router(router).WETH();
        address[] memory path = new address[](out == address(0) ? 2 : 3);
        path[0] = address(this);
        path[1] = weth;
        if (out != address(0)) {
            path[2] = out;
            try IV2Router(router).swapExactTokensForTokensSupportingFeeOnTransferTokens(amount, 0, path, address(this), block.timestamp) {
                return true;
            } catch {
                return false;
            }
        }
        try IV2Router(router).swapExactTokensForETHSupportingFeeOnTransferTokens(amount, 0, path, address(this), block.timestamp) {
            return true;
        } catch {
            return false;
        }
    }

    function _distribute(uint256 amount) internal {
        if (amount == 0 || totalShares == 0) return;
        magnifiedPerShare += (amount * MAG) / totalShares;
        totalDividends += amount;
        dividendsOwed += amount;
        emit DividendsDistributed(amount);
    }

    function _swapBack() internal {
        inSwap = true;
        uint256 liq = tokensForLiquidity;
        uint256 div = tokensForDividends;
        uint256 cap = swapThreshold * 20;
        if (liq + div > cap) {
            liq = (liq * cap) / (liq + div);
            div = cap - liq;
        }
        uint256 half = liq / 2;
        uint256 toEth = liq - half + (rewardToken == address(0) ? div : 0);
        uint256 before = address(this).balance;
        if (toEth == 0 || _swapTokens(toEth, address(0))) {
            uint256 gained = address(this).balance - before;
            uint256 ethLiq = toEth == 0 ? 0 : (gained * (liq - half)) / toEth;
            if (half > 0 && ethLiq > 0) {
                try IV2Router(router).addLiquidityETH{value: ethLiq}(address(this), half, 0, 0, lpBurn ? DEAD : owner, block.timestamp) {} catch {}
            }
            tokensForLiquidity -= liq;
            uint256 distributed;
            if (rewardToken == address(0)) {
                distributed = gained - ethLiq;
                tokensForDividends -= div;
            } else if (div > 0) {
                uint256 rb = _bal(rewardToken);
                if (_swapTokens(div, rewardToken)) {
                    distributed = _bal(rewardToken) - rb;
                    tokensForDividends -= div;
                }
            }
            _distribute(distributed);
            emit SwapBack(toEth, half, ethLiq, distributed);
        }
        inSwap = false;
    }

    // v1.4: appended storage (proxy-safe). Official token image link, changeable by the owner.
    string public logoURI;
    event LogoURISet(string uri);

    function setLogoURI(string calldata u) external onlyOwner {
        require(bytes(u).length <= 512, "too long");
        logoURI = u;
        emit LogoURISet(u);
    }
}

/// Airdrop helper: sends one token (pulled with allowance) or native coin to many wallets in one transaction.
contract EnryMultisend {
    event Multisent(address indexed token, address indexed from, uint256 count, uint256 total);

    function sendToken(address token, address[] calldata to, uint256[] calldata amounts) external {
        require(to.length == amounts.length && to.length > 0 && to.length <= 500, "lists");
        uint256 total;
        for (uint256 i; i < to.length; i++) {
            require(IERC20Min(token).transferFrom(msg.sender, to[i], amounts[i]), "transfer");
            total += amounts[i];
        }
        emit Multisent(token, msg.sender, to.length, total);
    }

    function sendNative(address[] calldata to, uint256[] calldata amounts) external payable {
        require(to.length == amounts.length && to.length > 0 && to.length <= 500, "lists");
        uint256 total;
        for (uint256 i; i < to.length; i++) {
            total += amounts[i];
            (bool ok, ) = payable(to[i]).call{value: amounts[i]}("");
            require(ok, "send");
        }
        require(total == msg.value, "value");
        emit Multisent(address(0), msg.sender, to.length, total);
    }
}

interface IERC20Min {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function balanceOf(address a) external view returns (uint256);
}

/// Shared owner logic: two-step ownership (propose + accept) and a public 48h delay for sensitive changes.
/// A delayed function called the first time is queued; the same call (same arguments) runs after 48h, within 14 days.
abstract contract EnryOwned {
    uint256 public constant CHANGE_DELAY = 48 hours;
    uint256 public constant CHANGE_GRACE = 14 days;
    address public owner;
    address public pendingOwner;
    mapping(bytes32 => uint256) public queuedAt;

    event OwnershipTransferStarted(address indexed previous, address indexed next);
    event OwnershipTransferred(address indexed previous, address indexed current);
    event ChangeQueued(bytes32 indexed id, bytes data, uint256 readyAt);
    event ChangeCancelled(bytes32 indexed id);

    modifier onlyOwner() {
        require(msg.sender == owner, "not owner");
        _;
    }

    function transferOwnership(address n) external onlyOwner {
        pendingOwner = n;
        emit OwnershipTransferStarted(owner, n);
    }

    function acceptOwnership() external {
        require(msg.sender == pendingOwner && msg.sender != address(0), "not pending owner");
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
        _ownerAccepted(msg.sender);
    }

    function cancelChange(bytes32 id) external onlyOwner {
        delete queuedAt[id];
        emit ChangeCancelled(id);
    }

    function _ownerAccepted(address) internal virtual {}

    function _delayed() internal returns (bool) {
        bytes32 id = keccak256(msg.data);
        uint256 t = queuedAt[id];
        if (t == 0 || block.timestamp > t + CHANGE_GRACE) {
            queuedAt[id] = block.timestamp + CHANGE_DELAY;
            emit ChangeQueued(id, msg.data, block.timestamp + CHANGE_DELAY);
            return false;
        }
        require(block.timestamp >= t, "timelock 48h");
        delete queuedAt[id];
        return true;
    }
}

/// ERC20 with a non-removable platform fee (1%-3%, set in the registry) on mint, transfer, buy, sell and burn
/// unless the creator paid the creation price (feeFree: no platform or market fee, fixed at deploy),
/// optional creator taxes (hard-capped, timelocked), protections, reflection, permit
/// and a pump.fun-style bonding curve market with a 1% native-coin fee.
contract EnryToken is EnryOwned {
    struct Config {
        string name;
        string symbol;
        uint256 supply;
        uint256 maxSupply;
        address registry;
        address owner;
        bool mintable;
        bool burnable;
        bool pausable;
        bool blacklistEnabled;
        bool manualTrading;
        uint256 maxWalletBps;
        uint256 maxTxBps;
        uint256 cooldown;
        uint16[3] taxes; // buy, sell, transfer (bps)
        uint16[4] split; // creator, burn, reflection, liquidity (bps of tax, sum 10000)
        bool curveEnabled;
        uint256 curveVirtualEth;
        string metadataURI;
        bool feeFree; // creation price paid: no platform/market fee in this token, ever
    }

    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    uint256 public constant MAX_PLATFORM_FEE_BPS = 300;
    uint256 public constant MAX_TAX_BPS = 1000;
    uint256 public constant MIN_LIMIT_BPS = 50;
    uint256 public constant MAX_COOLDOWN = 300;
    uint256 public constant TAX_TIMELOCK = 24 hours;
    address public constant REWARD_VAULT = address(0x000000000000000000000000000000000000dEaD);
    IEnryFeeRegistry public immutable registry;
    bool public immutable feeFree;

    address public taxWallet;
    bool public immutable mintable;
    bool public immutable burnable;
    bool public immutable pausable;
    bool public immutable blacklistEnabled;
    bool public immutable curveEnabled;
    bool public immutable reflectionAllowed;
    uint256 public immutable maxSupply;
    bool public paused;
    bool public tradingEnabled;
    uint256 public maxWallet;
    uint256 public maxTx;
    uint256 public cooldown;
    uint16[3] public taxes;
    uint16[4] public split;
    uint16[3] public pendingTaxes;
    uint16[4] public pendingSplit;
    uint256 public pendingEta;

    mapping(address => bool) public isExempt;
    mapping(address => bool) public isPair;
    mapping(address => bool) public blacklisted;
    mapping(address => bool) public whitelisted;
    mapping(address => uint256) public lastTx;

    uint256 public virtualEth;
    uint256 public virtualToken;
    uint256 public realEth;
    uint256 public curveSupply;
    string public metadataURI;
    bool private locked;

    // reflection (dividend-per-share)
    uint256 private constant MAG = 2 ** 128;
    uint256 public magnifiedPerShare;
    uint256 public totalShares;
    mapping(address => uint256) public shares;
    mapping(address => int256) private corrections;
    mapping(address => uint256) public withdrawnReflection;

    // EIP-2612
    bytes32 public immutable DOMAIN_SEPARATOR;
    bytes32 public constant PERMIT_TYPEHASH = keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");
    mapping(address => uint256) public nonces;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event PlatformFee(address indexed payer, address indexed recipient, uint256 amount, string action);
    event TaxTaken(address indexed payer, uint256 creator, uint256 burned, uint256 reflection, uint256 liquidity);
    event Trade(address indexed trader, bool isBuy, uint256 ethAmount, uint256 tokenAmount, uint256 marketFee, uint256 virtualEth, uint256 virtualToken);
    event ParamChanged(string param, address indexed account, uint256 value);
    event TaxesScheduled(uint16[3] taxes, uint16[4] split, uint256 eta);
    event TaxesApplied(uint16[3] taxes, uint16[4] split);
    event ReflectionClaimed(address indexed account, uint256 amount);

    modifier nonReentrant() {
        require(!locked, "reentrant");
        locked = true;
        _;
        locked = false;
    }

    constructor(Config memory c) {
        require(c.registry != address(0) && c.supply > 0, "config");
        _checkTaxes(c.taxes, c.split, c.split[2] > 0);
        name = c.name;
        symbol = c.symbol;
        registry = IEnryFeeRegistry(c.registry);
        feeFree = c.feeFree;
        address o = c.owner == address(0) ? msg.sender : c.owner;
        owner = o;
        taxWallet = o;
        mintable = c.mintable;
        burnable = c.burnable;
        pausable = c.pausable;
        blacklistEnabled = c.blacklistEnabled;
        curveEnabled = c.curveEnabled;
        reflectionAllowed = c.split[2] > 0;
        metadataURI = c.metadataURI;
        taxes = c.taxes;
        split = c.split;
        tradingEnabled = !c.manualTrading;
        uint256 total = c.supply * 1e18;
        maxSupply = c.maxSupply == 0 ? (c.mintable ? 0 : total) : c.maxSupply * 1e18;
        require(maxSupply == 0 || maxSupply >= total, "max supply");
        maxWallet = _limit(c.maxWalletBps, total);
        maxTx = _limit(c.maxTxBps, total);
        require(c.cooldown <= MAX_COOLDOWN, "cooldown");
        cooldown = c.cooldown;
        isExempt[o] = true;
        isExempt[REWARD_VAULT] = true;
        DOMAIN_SEPARATOR = keccak256(abi.encode(
            keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256(bytes(c.name)), keccak256(bytes("1")), block.chainid, address(this)));
        emit OwnershipTransferred(address(0), o);
        if (c.curveEnabled) {
            require(c.curveVirtualEth > 0, "virtual");
            require(!c.mintable, "curve: not with mintable");
            uint256 net = _mintWithFee(address(this), total, "emission");
            curveSupply = net;
            virtualToken = net;
            virtualEth = c.curveVirtualEth;
        } else {
            _mintWithFee(o, total, "emission");
        }
    }

    // ---------- ERC20 ----------
    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        _approve(msg.sender, spender, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 a = allowance[from][msg.sender];
        if (a != type(uint256).max) {
            require(a >= amount, "allowance");
            allowance[from][msg.sender] = a - amount;
        }
        _transfer(from, to, amount);
        return true;
    }

    function permit(address o, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s) external {
        require(block.timestamp <= deadline, "expired");
        require(uint256(s) <= 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0, "signature");
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR,
            keccak256(abi.encode(PERMIT_TYPEHASH, o, spender, value, nonces[o]++, deadline))));
        address signer = ecrecover(digest, v, r, s);
        require(signer != address(0) && signer == o, "signature");
        _approve(o, spender, value);
    }

    function feeRecipient() public view returns (address) {
        return registry.feeRecipient();
    }

    function platformFeeBps(address a, address b) public view returns (uint256) {
        return feeFree ? 0 : EnryFees.platform(registry, a, b);
    }

    function marketFeeBps(address a) public view returns (uint256) {
        return feeFree ? 0 : EnryFees.swap(registry, a);
    }

    function airdrop(address[] calldata to, uint256[] calldata amounts) external {
        require(to.length == amounts.length && to.length <= 200, "airdrop");
        for (uint256 i = 0; i < to.length; i++) _transfer(msg.sender, to[i], amounts[i]);
    }

    // ---------- Optional features ----------
    function mint(address to, uint256 amount) external onlyOwner {
        require(mintable, "not mintable");
        require(maxSupply == 0 || totalSupply + amount <= maxSupply, "max supply");
        _mintWithFee(to, amount, "mint");
    }

    function burn(uint256 amount) external {
        require(burnable && !paused, "burn");
        address fr = feeRecipient();
        uint256 fee = (amount * platformFeeBps(msg.sender, msg.sender)) / 10000;
        _move(msg.sender, fr, fee);
        if (fee > 0) emit PlatformFee(msg.sender, fr, fee, "burn");
        _burnFrom(msg.sender, amount - fee);
    }

    function claimReflection() external {
        uint256 amt = pendingReflection(msg.sender);
        require(amt > 0, "nothing");
        withdrawnReflection[msg.sender] += amt;
        _move(REWARD_VAULT, msg.sender, amt);
        emit ReflectionClaimed(msg.sender, amt);
    }

    function pendingReflection(address a) public view returns (uint256) {
        int256 acc = int256(magnifiedPerShare * shares[a]) + corrections[a];
        uint256 total = acc > 0 ? uint256(acc) / MAG : 0;
        uint256 w = withdrawnReflection[a];
        return total > w ? total - w : 0;
    }

    // ---------- Owner controls (bounded) ----------
    // Restrictive changes (pause, tighter limits, blacklisting) wait 48h; relaxing them is immediate.
    bool public blacklistRevoked;

    function setPaused(bool state) external onlyOwner {
        require(pausable, "not pausable");
        if (state && !_delayed()) return;
        paused = state;
        emit ParamChanged("paused", address(0), state ? 1 : 0);
    }

    function enableTrading() external onlyOwner {
        tradingEnabled = true;
        emit ParamChanged("tradingEnabled", address(0), 1);
    }

    function setLimits(uint256 maxWalletBps, uint256 maxTxBps) external onlyOwner {
        uint256 w = _limit(maxWalletBps, totalSupply);
        uint256 t = _limit(maxTxBps, totalSupply);
        if ((_tighter(w, maxWallet) || _tighter(t, maxTx)) && !_delayed()) return;
        maxWallet = w;
        maxTx = t;
        emit ParamChanged("maxWalletBps", address(0), maxWalletBps);
        emit ParamChanged("maxTxBps", address(0), maxTxBps);
    }

    function setCooldown(uint256 secs) external onlyOwner {
        require(secs <= MAX_COOLDOWN, "cooldown");
        cooldown = secs;
        emit ParamChanged("cooldown", address(0), secs);
    }

    function scheduleTaxes(uint16[3] calldata t, uint16[4] calldata s) external onlyOwner {
        _checkTaxes(t, s, reflectionAllowed);
        // Immediate only if no rate rises AND the split is unchanged: moving the split waits the timelock too.
        if (t[0] <= taxes[0] && t[1] <= taxes[1] && t[2] <= taxes[2] && keccak256(abi.encode(s)) == keccak256(abi.encode(split))) {
            taxes = t;
            split = s;
            pendingEta = 0;
            emit TaxesApplied(t, s);
            return;
        }
        pendingTaxes = t;
        pendingSplit = s;
        pendingEta = block.timestamp + TAX_TIMELOCK;
        emit TaxesScheduled(t, s, pendingEta);
    }

    function applyTaxes() external {
        require(pendingEta != 0 && block.timestamp >= pendingEta, "timelock");
        taxes = pendingTaxes;
        split = pendingSplit;
        pendingEta = 0;
        emit TaxesApplied(taxes, split);
    }

    function setTaxWallet(address w) external onlyOwner {
        require(w != address(0), "zero");
        taxWallet = w;
        emit ParamChanged("taxWallet", w, 0);
    }

    function setExempt(address a, bool v) external onlyOwner {
        isExempt[a] = v;
        emit ParamChanged("exempt", a, v ? 1 : 0);
    }

    function setPair(address a, bool v) external onlyOwner {
        isPair[a] = v;
        _sync(a);
        emit ParamChanged("pair", a, v ? 1 : 0);
    }

    function setBlacklist(address a, bool v) external onlyOwner {
        require(blacklistEnabled && !blacklistRevoked, "no blacklist");
        if (v && !_delayed()) return;
        blacklisted[a] = v;
        emit ParamChanged("blacklist", a, v ? 1 : 0);
    }

    /// Switches the blacklist off forever: every address is free again and nobody can be blocked anymore.
    function revokeBlacklist() external onlyOwner {
        require(blacklistEnabled, "no blacklist");
        blacklistRevoked = true;
        emit ParamChanged("blacklistRevoked", address(0), 1);
    }

    function setWhitelist(address[] calldata list, bool v) external onlyOwner {
        for (uint256 i = 0; i < list.length; i++) {
            whitelisted[list[i]] = v;
            emit ParamChanged("whitelist", list[i], v ? 1 : 0);
        }
    }

    function _ownerAccepted(address n) internal override {
        isExempt[n] = true;
    }

    function renounceOwnership() external onlyOwner {
        emit OwnershipTransferred(owner, address(0));
        owner = address(0);
        pendingOwner = address(0);
    }

    function getTaxes() external view returns (uint16[3] memory, uint16[4] memory, uint16[3] memory, uint16[4] memory, uint256) {
        return (taxes, split, pendingTaxes, pendingSplit, pendingEta);
    }

    // ---------- Bonding curve ----------
    function quoteBuy(uint256 ethValue) public view returns (uint256 tokensOut, uint256 received) {
        uint256 ethIn = ethValue - (ethValue * marketFeeBps(msg.sender)) / 10000;
        uint256 newVE = virtualEth + ethIn;
        uint256 newVT = (virtualEth * virtualToken + newVE - 1) / newVE;
        tokensOut = virtualToken - newVT;
        received = tokensOut - (tokensOut * (platformFeeBps(address(this), msg.sender) + taxes[0])) / 10000;
    }

    function quoteSell(uint256 amount) public view returns (uint256 ethOut, uint256 net) {
        uint256 received = amount - (amount * (platformFeeBps(msg.sender, address(this)) + taxes[1])) / 10000;
        uint256 newVT = virtualToken + received;
        uint256 newVE = (virtualEth * virtualToken + newVT - 1) / newVT;
        ethOut = virtualEth - newVE;
        net = ethOut - (ethOut * marketFeeBps(msg.sender)) / 10000;
    }

    function buy(uint256 minOut) external payable nonReentrant {
        require(curveEnabled && msg.value > 0, "curve");
        uint256 mfee = (msg.value * marketFeeBps(msg.sender)) / 10000;
        uint256 ethIn = msg.value - mfee;
        uint256 newVE = virtualEth + ethIn;
        uint256 newVT = (virtualEth * virtualToken + newVE - 1) / newVE;
        uint256 out = virtualToken - newVT;
        require(out > 0 && out <= balanceOf[address(this)], "liquidity");
        virtualEth = newVE;
        virtualToken = newVT;
        realEth += ethIn;
        uint256 received = _transfer(address(this), msg.sender, out);
        require(received >= minOut, "slippage");
        address fr = feeRecipient();
        _sendEth(fr, mfee);
        emit PlatformFee(msg.sender, fr, mfee, "market-buy");
        emit Trade(msg.sender, true, msg.value, received, mfee, virtualEth, virtualToken);
    }

    function sell(uint256 amount, uint256 minEthOut) external nonReentrant {
        require(curveEnabled && amount > 0, "curve");
        uint256 vt0 = virtualToken;
        uint256 received = _transfer(msg.sender, address(this), amount);
        uint256 liqAdded = virtualToken - vt0;
        uint256 newVT = vt0 + received;
        uint256 newVE = (virtualEth * vt0 + newVT - 1) / newVT;
        uint256 ethOut = virtualEth - newVE;
        require(ethOut <= realEth, "reserve");
        virtualEth = newVE;
        virtualToken = newVT + liqAdded;
        realEth -= ethOut;
        uint256 mfee = (ethOut * marketFeeBps(msg.sender)) / 10000;
        uint256 net = ethOut - mfee;
        require(net >= minEthOut, "slippage");
        address fr = feeRecipient();
        _sendEth(fr, mfee);
        _sendEth(msg.sender, net);
        emit PlatformFee(msg.sender, fr, mfee, "market-sell");
        emit Trade(msg.sender, false, net, amount, mfee, virtualEth, virtualToken);
    }

    // ---------- Internals ----------
    function _tighter(uint256 n, uint256 cur) internal pure returns (bool) {
        return n != 0 && (cur == 0 || n < cur);
    }

    function _limit(uint256 bps, uint256 supply) internal pure returns (uint256) {
        require(bps == 0 || (bps >= MIN_LIMIT_BPS && bps <= 10000), "limit");
        return bps == 0 ? 0 : (supply * bps) / 10000;
    }

    function _checkTaxes(uint16[3] memory t, uint16[4] memory s, bool reflOk) internal pure {
        require(t[0] <= MAX_TAX_BPS && t[1] <= MAX_TAX_BPS && t[2] <= MAX_TAX_BPS, "tax cap");
        require(uint256(s[0]) + s[1] + s[2] + s[3] == 10000, "split");
        require(s[2] == 0 || reflOk, "reflection");
    }

    function _approve(address o, address spender, uint256 amount) internal {
        allowance[o][spender] = amount;
        emit Approval(o, spender, amount);
    }

    function _sync(address a) internal {
        if (!reflectionAllowed) return;
        uint256 ns = (a == address(this) || a == REWARD_VAULT || isPair[a]) ? 0 : balanceOf[a];
        uint256 os = shares[a];
        if (ns == os) return;
        if (ns > os) {
            corrections[a] -= int256(magnifiedPerShare * (ns - os));
            totalShares += ns - os;
        } else {
            corrections[a] += int256(magnifiedPerShare * (os - ns));
            totalShares -= os - ns;
        }
        shares[a] = ns;
    }

    function _mintWithFee(address to, uint256 amount, string memory action) internal returns (uint256 net) {
        address fr = feeRecipient();
        uint256 fee = (amount * platformFeeBps(msg.sender, to)) / 10000;
        net = amount - fee;
        totalSupply += amount;
        balanceOf[fr] += fee;
        balanceOf[to] += net;
        _sync(fr);
        _sync(to);
        if (fee > 0) {
            emit Transfer(address(0), fr, fee);
            emit PlatformFee(to, fr, fee, action);
        }
        emit Transfer(address(0), to, net);
    }

    function _burnFrom(address from, uint256 amount) internal {
        require(balanceOf[from] >= amount, "balance");
        unchecked {
            balanceOf[from] -= amount;
            totalSupply -= amount;
        }
        _sync(from);
        emit Transfer(from, address(0), amount);
    }

    function _move(address from, address to, uint256 amount) internal {
        if (amount == 0) return;
        require(balanceOf[from] >= amount, "balance");
        unchecked {
            balanceOf[from] -= amount;
        }
        balanceOf[to] += amount;
        _sync(from);
        _sync(to);
        emit Transfer(from, to, amount);
    }

    function _takeTax(address from, uint256 tax) internal {
        uint256 c = (tax * split[0]) / 10000;
        uint256 b = (tax * split[1]) / 10000;
        uint256 r = (tax * split[2]) / 10000;
        uint256 l = tax - c - b - r;
        _move(from, taxWallet, c);
        if (b > 0) _burnFrom(from, b);
        if (r > 0) {
            if (totalShares > 0) {
                _move(from, REWARD_VAULT, r);
                magnifiedPerShare += (r * MAG) / totalShares;
            } else {
                _move(from, taxWallet, r);
            }
        }
        if (l > 0) {
            if (curveEnabled) {
                _move(from, address(this), l);
                virtualToken += l;
            } else {
                _move(from, taxWallet, l);
            }
        }
        emit TaxTaken(from, c, b, r, l);
    }

    function _transfer(address from, address to, uint256 amount) internal returns (uint256 net) {
        bool privileged = isExempt[from] || isExempt[to];
        require(!paused || from == owner || to == owner, "paused");
        if (blacklistEnabled && !blacklistRevoked) require(!blacklisted[from] && !blacklisted[to], "blacklisted");
        if (!tradingEnabled) require(privileged || whitelisted[from] || whitelisted[to], "trading not enabled");
        bool isBuy = from == address(this) || isPair[from];
        bool isSell = to == address(this) || isPair[to];
        if (!privileged) {
            if (maxTx > 0) require(amount <= maxTx, "max tx");
            if (cooldown > 0) {
                address user = isBuy ? to : from;
                require(block.timestamp >= lastTx[user] + cooldown, "cooldown");
                lastTx[user] = block.timestamp;
            }
        }
        address fr = feeRecipient();
        uint256 fee = (amount * platformFeeBps(from, to)) / 10000;
        uint256 tax = privileged ? 0 : (amount * taxes[isBuy ? 0 : (isSell ? 1 : 2)]) / 10000;
        net = amount - fee - tax;
        if (fee > 0) {
            _move(from, fr, fee);
            emit PlatformFee(from, fr, fee, "transfer");
        }
        if (tax > 0) _takeTax(from, tax);
        _move(from, to, net);
        if (maxWallet > 0 && !privileged && !isSell && to != fr) {
            require(balanceOf[to] <= maxWallet, "max wallet");
        }
    }

    function _sendEth(address to, uint256 amount) internal {
        if (amount == 0) return;
        (bool ok, ) = payable(to).call{value: amount}("");
        require(ok, "eth send");
    }
}

interface IV2Router {
    function factory() external view returns (address);
    function WETH() external view returns (address);
    function addLiquidityETH(address token, uint256 amountTokenDesired, uint256 amountTokenMin, uint256 amountETHMin, address to, uint256 deadline)
        external payable returns (uint256, uint256, uint256);
    function swapExactETHForTokensSupportingFeeOnTransferTokens(uint256 amountOutMin, address[] calldata path, address to, uint256 deadline) external payable;
    function swapExactTokensForETHSupportingFeeOnTransferTokens(uint256 amountIn, uint256 amountOutMin, address[] calldata path, address to, uint256 deadline) external;
    function swapExactTokensForTokensSupportingFeeOnTransferTokens(uint256 amountIn, uint256 amountOutMin, address[] calldata path, address to, uint256 deadline) external;
}

interface IV2Factory {
    function createPair(address a, address b) external returns (address);
}

/// Pro token for exchanges: pool created at launch on a Uniswap-V2-style DEX; taxes (buy/sell/transfer, each max 10%)
/// split into marketing, auto-burn, auto-liquidity and holder dividends (native coin or a chosen token).
/// Capped mint, burn, permit, custom decimals, supply recipient. Tax increases wait 24h; swaps never block transfers.
contract EnryTokenPro is EnryOwned {
    struct ProConfig {
        string name;
        string symbol;
        uint8 decimals;
        uint256 supply;
        uint256 maxSupply;
        address registry;
        address owner;
        address recipient;
        bool mintable;
        bool burnable;
        address router;
        address rewardToken; // 0 = native coin
        bool lpBurn;
        uint16[3] taxes; // buy, sell, transfer (bps)
        uint16[4] split; // marketing, burn, liquidity, dividends (bps of tax, sum 10000)
        bool feeFree; // creation price paid: no platform fee in this token, ever
    }

    string public name;
    string public symbol;
    uint8 public immutable decimals;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    uint256 public constant MAX_TAX_BPS = 1000;
    uint256 public constant TAX_TIMELOCK = 24 hours;
    address public constant DEAD = address(0x000000000000000000000000000000000000dEaD);
    IEnryFeeRegistry public immutable registry;
    bool public immutable feeFree;
    bool public immutable mintable;
    bool public immutable burnable;
    uint256 public immutable maxSupply;
    address public immutable router;
    address public immutable pair;
    address public immutable weth;
    address public immutable rewardToken;
    bool public immutable lpBurn;

    address public marketingWallet;
    uint16[3] public taxes;
    uint16[4] public split;
    uint16[3] public pendingTaxes;
    uint16[4] public pendingSplit;
    uint256 public pendingEta;
    mapping(address => bool) public isExempt;
    mapping(address => bool) public isPair;
    mapping(address => bool) public dividendExcluded;
    uint256 public swapThreshold;
    uint256 public tokensForLiquidity;
    uint256 public tokensForDividends;
    bool private inSwap;
    bool private locked;

    uint256 private constant MAG = 2 ** 128;
    uint256 public magnifiedPerShare;
    uint256 public totalShares;
    mapping(address => uint256) public shares;
    mapping(address => int256) private corrections;
    mapping(address => uint256) public withdrawnDividends;
    uint256 public totalDividends;
    uint256 public dividendsOwed;
    bool public divTracking;

    bytes32 public immutable DOMAIN_SEPARATOR;
    bytes32 public constant PERMIT_TYPEHASH = keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");
    mapping(address => uint256) public nonces;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event PlatformFee(address indexed payer, address indexed recipient, uint256 amount, string action);
    event TaxTaken(address indexed payer, uint256 marketing, uint256 burned, uint256 liquidity, uint256 dividends);
    event TaxesScheduled(uint16[3] taxes, uint16[4] split, uint256 eta);
    event TaxesApplied(uint16[3] taxes, uint16[4] split);
    event ParamChanged(string param, address indexed account, uint256 value);
    event SwapBack(uint256 tokensSwapped, uint256 liquidityTokens, uint256 liquidityEth, uint256 dividends);
    event DividendsDistributed(uint256 amount);
    event DividendClaimed(address indexed account, uint256 amount);
    event Recovered(address indexed token, address indexed to, uint256 amount);

    modifier nonReentrant() {
        require(!locked, "reentrant");
        locked = true;
        _;
        locked = false;
    }

    constructor(ProConfig memory c) {
        require(c.registry != address(0) && c.supply > 0 && c.decimals <= 18, "config");
        _checkTaxes(c.taxes, c.split, c.router);
        name = c.name;
        symbol = c.symbol;
        decimals = c.decimals;
        registry = IEnryFeeRegistry(c.registry);
        feeFree = c.feeFree;
        address o = c.owner == address(0) ? msg.sender : c.owner;
        address r = c.recipient == address(0) ? o : c.recipient;
        owner = o;
        marketingWallet = o;
        mintable = c.mintable;
        burnable = c.burnable;
        lpBurn = c.lpBurn;
        rewardToken = c.rewardToken;
        uint256 total = c.supply * (10 ** c.decimals);
        uint256 cap = c.mintable ? c.maxSupply * (10 ** c.decimals) : total;
        require(cap == 0 || cap >= total, "max supply");
        maxSupply = cap;
        address w;
        address p;
        if (c.router != address(0)) {
            w = IV2Router(c.router).WETH();
            require(c.rewardToken != w, "reward: use native");
            p = IV2Factory(IV2Router(c.router).factory()).createPair(address(this), w);
            isPair[p] = true;
            dividendExcluded[p] = true;
            dividendExcluded[c.router] = true;
            allowance[address(this)][c.router] = type(uint256).max;
        }
        router = c.router;
        weth = w;
        pair = p;
        dividendExcluded[address(this)] = true;
        dividendExcluded[DEAD] = true;
        dividendExcluded[address(0)] = true;
        isExempt[o] = true;
        isExempt[r] = true;
        isExempt[address(this)] = true;
        taxes = c.taxes;
        split = c.split;
        divTracking = c.split[3] > 0;
        swapThreshold = total / 2000;
        DOMAIN_SEPARATOR = keccak256(abi.encode(
            keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256(bytes(c.name)), keccak256(bytes("1")), block.chainid, address(this)));
        emit OwnershipTransferred(address(0), o);
        _mintWithFee(r, total, "emission");
    }

    receive() external payable {}

    // ---------- ERC20 ----------
    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        _approve(msg.sender, spender, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 a = allowance[from][msg.sender];
        if (a != type(uint256).max) {
            require(a >= amount, "allowance");
            allowance[from][msg.sender] = a - amount;
        }
        _transfer(from, to, amount);
        return true;
    }

    function permit(address o, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s) external {
        require(block.timestamp <= deadline, "expired");
        require(uint256(s) <= 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0, "signature");
        require(uint256(s) <= 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0, "signature");
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR,
            keccak256(abi.encode(PERMIT_TYPEHASH, o, spender, value, nonces[o]++, deadline))));
        address signer = ecrecover(digest, v, r, s);
        require(signer != address(0) && signer == o, "signature");
        _approve(o, spender, value);
    }

    function feeRecipient() public view returns (address) {
        return registry.feeRecipient();
    }

    function platformFeeBps(address a, address b) public view returns (uint256) {
        return feeFree ? 0 : EnryFees.platform(registry, a, b);
    }

    function getTaxes() external view returns (uint16[3] memory, uint16[4] memory, uint16[3] memory, uint16[4] memory, uint256) {
        return (taxes, split, pendingTaxes, pendingSplit, pendingEta);
    }

    // ---------- Mint / burn ----------
    function mint(address to, uint256 amount) external onlyOwner {
        require(mintable, "not mintable");
        require(maxSupply == 0 || totalSupply + amount <= maxSupply, "max supply");
        _mintWithFee(to, amount, "mint");
    }

    function burn(uint256 amount) external {
        require(burnable, "burn");
        address fr = feeRecipient();
        uint256 fee = (amount * platformFeeBps(msg.sender, msg.sender)) / 10000;
        _move(msg.sender, fr, fee);
        if (fee > 0) emit PlatformFee(msg.sender, fr, fee, "burn");
        _burn(msg.sender, amount - fee);
    }

    // ---------- Dividends ----------
    function pendingDividend(address a) public view returns (uint256) {
        int256 acc = int256(magnifiedPerShare * shares[a]) + corrections[a];
        uint256 total = acc > 0 ? uint256(acc) / MAG : 0;
        uint256 w = withdrawnDividends[a];
        return total > w ? total - w : 0;
    }

    function claimDividend() external nonReentrant {
        uint256 amt = pendingDividend(msg.sender);
        require(amt > 0, "nothing");
        withdrawnDividends[msg.sender] += amt;
        dividendsOwed -= amt;
        if (rewardToken == address(0)) {
            (bool ok, ) = payable(msg.sender).call{value: amt}("");
            require(ok, "send");
        } else {
            _safeTransfer(rewardToken, msg.sender, amt);
        }
        emit DividendClaimed(msg.sender, amt);
    }

    // ---------- Owner controls (bounded) ----------
    function setTaxes(uint16[3] calldata t, uint16[4] calldata s) external onlyOwner {
        _checkTaxes(t, s, router);
        // Immediate only if no rate rises AND the split is unchanged: moving the split waits the timelock too.
        if (t[0] <= taxes[0] && t[1] <= taxes[1] && t[2] <= taxes[2] && keccak256(abi.encode(s)) == keccak256(abi.encode(split))) {
            taxes = t;
            split = s;
            if (s[3] > 0) divTracking = true;
            pendingEta = 0;
            emit TaxesApplied(t, s);
            return;
        }
        pendingTaxes = t;
        pendingSplit = s;
        pendingEta = block.timestamp + TAX_TIMELOCK;
        emit TaxesScheduled(t, s, pendingEta);
    }

    function applyTaxes() external {
        require(pendingEta != 0 && block.timestamp >= pendingEta, "timelock");
        taxes = pendingTaxes;
        split = pendingSplit;
        if (split[3] > 0) divTracking = true;
        pendingEta = 0;
        emit TaxesApplied(taxes, split);
    }

    /// Registers holders when dividends are switched on after launch (anyone can call; only sets shares = balance).
    function syncDividends(address[] calldata list) external {
        for (uint256 i; i < list.length; i++) _sync(list[i]);
    }

    function cancelTaxes() external onlyOwner {
        pendingEta = 0;
        emit TaxesScheduled(pendingTaxes, pendingSplit, 0);
    }

    function setMarketingWallet(address w) external onlyOwner {
        require(w != address(0), "zero");
        marketingWallet = w;
        emit ParamChanged("marketingWallet", w, 0);
    }

    function setExempt(address a, bool v) external onlyOwner {
        isExempt[a] = v;
        emit ParamChanged("exempt", a, v ? 1 : 0);
    }

    // Excluding a holder from dividends or marking a new pair (sell tax) waits 48h; undoing is immediate.
    function setDividendExcluded(address a, bool v) external onlyOwner {
        require(a != pair && a != address(this) && a != DEAD && a != address(0), "fixed");
        if (v && !_delayed()) return;
        dividendExcluded[a] = v;
        _sync(a);
        emit ParamChanged("dividendExcluded", a, v ? 1 : 0);
    }

    function setPair(address a, bool v) external onlyOwner {
        require(a != pair && a != address(0), "fixed");
        if (v && !_delayed()) return;
        isPair[a] = v;
        dividendExcluded[a] = v;
        _sync(a);
        emit ParamChanged("pair", a, v ? 1 : 0);
    }

    function setSwapThreshold(uint256 amount) external onlyOwner {
        require(amount >= totalSupply / 100000 && amount <= totalSupply / 100, "threshold");
        swapThreshold = amount;
        emit ParamChanged("swapThreshold", address(0), amount);
    }

    function swapBack() external onlyOwner {
        require(router != address(0) && !inSwap, "swap");
        _swapBack();
    }

    function recoverToken(address token, address to, uint256 amount) external onlyOwner nonReentrant {
        require(to != address(0) && amount > 0, "params");
        if (token == address(this)) {
            require(amount + tokensForLiquidity + tokensForDividends <= balanceOf[address(this)], "reserved");
            _move(address(this), to, amount);
        } else if (token == address(0)) {
            require(amount + (rewardToken == address(0) ? dividendsOwed : 0) <= address(this).balance, "reserved");
            (bool ok, ) = payable(to).call{value: amount}("");
            require(ok, "send");
        } else {
            if (token == rewardToken) require(amount + dividendsOwed <= _balanceOf(token), "reserved");
            _safeTransfer(token, to, amount);
        }
        emit Recovered(token, to, amount);
    }

    function _ownerAccepted(address n) internal override {
        isExempt[n] = true;
    }

    function renounceOwnership() external onlyOwner {
        emit OwnershipTransferred(owner, address(0));
        owner = address(0);
        pendingOwner = address(0);
    }

    // ---------- Internals ----------
    function _checkTaxes(uint16[3] memory t, uint16[4] memory s, address r) internal pure {
        require(t[0] <= MAX_TAX_BPS && t[1] <= MAX_TAX_BPS && t[2] <= MAX_TAX_BPS, "tax cap 10%");
        require(uint256(s[0]) + s[1] + s[2] + s[3] == 10000, "split");
        require(r != address(0) || uint256(s[2]) + s[3] == 0, "router");
    }

    function _approve(address o, address spender, uint256 amount) internal {
        allowance[o][spender] = amount;
        emit Approval(o, spender, amount);
    }

    function _balanceOf(address token) internal view returns (uint256) {
        (bool ok, bytes memory d) = token.staticcall(abi.encodeWithSelector(IERC20Min.balanceOf.selector, address(this)));
        return ok && d.length == 32 ? abi.decode(d, (uint256)) : 0;
    }

    function _safeTransfer(address token, address to, uint256 amount) internal {
        (bool ok, bytes memory d) = token.call(abi.encodeWithSelector(IERC20Min.transfer.selector, to, amount));
        require(ok && (d.length == 0 || abi.decode(d, (bool))), "transfer");
    }

    function _sync(address a) internal {
        if (!divTracking) return;
        uint256 ns = dividendExcluded[a] ? 0 : balanceOf[a];
        uint256 os = shares[a];
        if (ns == os) return;
        if (ns > os) {
            corrections[a] -= int256(magnifiedPerShare * (ns - os));
            totalShares += ns - os;
        } else {
            corrections[a] += int256(magnifiedPerShare * (os - ns));
            totalShares -= os - ns;
        }
        shares[a] = ns;
    }

    function _mintWithFee(address to, uint256 amount, string memory action) internal {
        address fr = feeRecipient();
        uint256 fee = (amount * platformFeeBps(msg.sender, to)) / 10000;
        totalSupply += amount;
        balanceOf[fr] += fee;
        balanceOf[to] += amount - fee;
        _sync(fr);
        _sync(to);
        if (fee > 0) {
            emit Transfer(address(0), fr, fee);
            emit PlatformFee(to, fr, fee, action);
        }
        emit Transfer(address(0), to, amount - fee);
    }

    function _burn(address from, uint256 amount) internal {
        require(balanceOf[from] >= amount, "balance");
        unchecked {
            balanceOf[from] -= amount;
            totalSupply -= amount;
        }
        _sync(from);
        emit Transfer(from, address(0), amount);
    }

    function _move(address from, address to, uint256 amount) internal {
        if (amount == 0) return;
        require(balanceOf[from] >= amount, "balance");
        unchecked {
            balanceOf[from] -= amount;
        }
        balanceOf[to] += amount;
        _sync(from);
        _sync(to);
        emit Transfer(from, to, amount);
    }

    function _takeTax(address from, uint256 tax) internal {
        uint256 b = (tax * split[1]) / 10000;
        uint256 l = (tax * split[2]) / 10000;
        uint256 d = (tax * split[3]) / 10000;
        uint256 m = tax - b - l - d;
        _move(from, marketingWallet, m);
        if (b > 0) _burn(from, b);
        if (l + d > 0) {
            _move(from, address(this), l + d);
            tokensForLiquidity += l;
            tokensForDividends += d;
        }
        emit TaxTaken(from, m, b, l, d);
    }

    function _transfer(address from, address to, uint256 amount) internal {
        require(to != address(0), "zero");
        if (from == address(this)) {
            _move(from, to, amount);
            return;
        }
        bool isBuy = isPair[from];
        bool isSell = isPair[to];
        if (isSell && !inSwap && router != address(0) && tokensForLiquidity + tokensForDividends >= swapThreshold) _swapBack();
        address fr = feeRecipient();
        uint256 fee = (amount * platformFeeBps(from, to)) / 10000;
        uint256 tax = (inSwap || isExempt[from] || isExempt[to]) ? 0 : (amount * taxes[isBuy ? 0 : (isSell ? 1 : 2)]) / 10000;
        if (fee > 0) {
            _move(from, fr, fee);
            emit PlatformFee(from, fr, fee, "transfer");
        }
        if (tax > 0) _takeTax(from, tax);
        _move(from, to, amount - fee - tax);
    }

    function _swapTokens(uint256 amount, address out) internal returns (bool) {
        address[] memory path = new address[](out == address(0) ? 2 : 3);
        path[0] = address(this);
        path[1] = weth;
        if (out != address(0)) {
            path[2] = out;
            try IV2Router(router).swapExactTokensForTokensSupportingFeeOnTransferTokens(amount, 0, path, address(this), block.timestamp) {
                return true;
            } catch {
                return false;
            }
        }
        try IV2Router(router).swapExactTokensForETHSupportingFeeOnTransferTokens(amount, 0, path, address(this), block.timestamp) {
            return true;
        } catch {
            return false;
        }
    }

    function _distribute(uint256 amount) internal {
        if (amount == 0 || totalShares == 0) return;
        magnifiedPerShare += (amount * MAG) / totalShares;
        totalDividends += amount;
        dividendsOwed += amount;
        emit DividendsDistributed(amount);
    }

    function _swapBack() internal {
        inSwap = true;
        uint256 liq = tokensForLiquidity;
        uint256 div = tokensForDividends;
        uint256 cap = swapThreshold * 20;
        if (liq + div > cap) {
            liq = (liq * cap) / (liq + div);
            div = cap - liq;
        }
        uint256 half = liq / 2;
        uint256 toEth = liq - half + (rewardToken == address(0) ? div : 0);
        uint256 before = address(this).balance;
        if (toEth == 0 || _swapTokens(toEth, address(0))) {
            uint256 gained = address(this).balance - before;
            uint256 ethLiq = toEth == 0 ? 0 : (gained * (liq - half)) / toEth;
            if (half > 0 && ethLiq > 0) {
                address lpTo = lpBurn || owner == address(0) ? DEAD : owner;
                try IV2Router(router).addLiquidityETH{value: ethLiq}(address(this), half, 0, 0, lpTo, block.timestamp) {} catch {}
            }
            tokensForLiquidity -= liq;
            uint256 distributed;
            if (rewardToken == address(0)) {
                distributed = gained - ethLiq;
                tokensForDividends -= div;
            } else if (div > 0) {
                uint256 rb = _balanceOf(rewardToken);
                if (_swapTokens(div, rewardToken)) {
                    distributed = _balanceOf(rewardToken) - rb;
                    tokensForDividends -= div;
                }
            }
            _distribute(distributed);
            emit SwapBack(toEth, half, ethLiq, distributed);
        }
        inSwap = false;
    }
}


/// Staking add-on: stake an Enrycoin token, earn rewards funded by the token owner over a period.
/// The reward clock is paused while nobody stakes, so no reward is ever stranded; tokens not owed to anyone can be recovered.
contract EnryStaking is EnryOwned {
    IERC20Min public immutable token;
    uint256 public rewardRate;
    uint256 public periodFinish;
    uint256 public lastUpdate;
    uint256 public rewardPerTokenStored;
    uint256 public totalStaked;
    uint256 public rewardReserved;
    mapping(address => uint256) public staked;
    mapping(address => uint256) public paidPerToken;
    mapping(address => uint256) public rewards;
    bool private locked;

    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 amount);
    event RewardAdded(uint256 amount, uint256 duration);
    event EmergencyWithdrawn(address indexed user, uint256 amount, uint256 forfeited);
    event Recovered(address indexed to, uint256 amount);

    modifier nonReentrant() {
        require(!locked, "reentrant");
        locked = true;
        _;
        locked = false;
    }

    constructor(address t) {
        token = IERC20Min(t);
        owner = msg.sender;
        emit OwnershipTransferred(address(0), msg.sender);
    }

    function lastApplicable() public view returns (uint256) {
        return block.timestamp < periodFinish ? block.timestamp : periodFinish;
    }

    function rewardPerToken() public view returns (uint256) {
        if (totalStaked == 0) return rewardPerTokenStored;
        return rewardPerTokenStored + ((lastApplicable() - lastUpdate) * rewardRate * 1e18) / totalStaked;
    }

    function earned(address a) public view returns (uint256) {
        return (staked[a] * (rewardPerToken() - paidPerToken[a])) / 1e18 + rewards[a];
    }

    modifier update(address a) {
        if (totalStaked == 0 && lastUpdate < periodFinish) {
            periodFinish = block.timestamp + (periodFinish - lastUpdate);
            lastUpdate = block.timestamp;
        } else {
            rewardPerTokenStored = rewardPerToken();
            lastUpdate = lastApplicable();
        }
        if (a != address(0)) {
            rewards[a] = earned(a);
            paidPerToken[a] = rewardPerTokenStored;
        }
        _;
    }

    function stake(uint256 amount) external nonReentrant update(msg.sender) {
        uint256 before = token.balanceOf(address(this));
        require(token.transferFrom(msg.sender, address(this), amount), "transfer");
        uint256 got = token.balanceOf(address(this)) - before;
        staked[msg.sender] += got;
        totalStaked += got;
        unlockAt[msg.sender] = block.timestamp + lockSeconds;
        emit Staked(msg.sender, got);
    }

    // Optional lock (set once by the owner before anyone stakes): each new stake restarts the holder's lock.
    uint256 public lockSeconds;
    mapping(address => uint256) public unlockAt;

    function setLock(uint256 s) external onlyOwner {
        require(totalStaked == 0 && s <= 730 days, "lock");
        lockSeconds = s;
    }

    function _withdraw(uint256 amount) internal {
        require(amount > 0 && staked[msg.sender] >= amount, "amount");
        require(block.timestamp >= unlockAt[msg.sender], "locked");
        staked[msg.sender] -= amount;
        totalStaked -= amount;
        require(token.transfer(msg.sender, amount), "transfer");
        emit Withdrawn(msg.sender, amount);
    }

    function _claim() internal {
        uint256 r = rewards[msg.sender];
        if (r > 0) {
            rewards[msg.sender] = 0;
            rewardReserved -= r;
            require(token.transfer(msg.sender, r), "transfer");
            emit RewardPaid(msg.sender, r);
        }
    }

    function withdraw(uint256 amount) external nonReentrant update(msg.sender) {
        _withdraw(amount);
    }

    function claim() external nonReentrant update(msg.sender) {
        _claim();
    }

    /// One single transfer (stake + rewards), so a token cooldown cannot make the second transfer revert.
    function exit() external nonReentrant update(msg.sender) {
        uint256 amt = staked[msg.sender];
        require(amt > 0 && block.timestamp >= unlockAt[msg.sender], "locked or empty");
        uint256 r = rewards[msg.sender];
        rewards[msg.sender] = 0;
        rewardReserved -= r;
        staked[msg.sender] = 0;
        totalStaked -= amt;
        require(token.transfer(msg.sender, amt + r), "transfer");
        emit Withdrawn(msg.sender, amt);
        if (r > 0) emit RewardPaid(msg.sender, r);
    }

    /// Takes the whole stake back (after the lock) and gives up the rewards: they go back to the pool.
    function emergencyWithdraw() external nonReentrant update(msg.sender) {
        uint256 amt = staked[msg.sender];
        uint256 lost = rewards[msg.sender];
        rewards[msg.sender] = 0;
        rewardReserved -= lost;
        _withdraw(amt);
        emit EmergencyWithdrawn(msg.sender, amt, lost);
    }

    function addRewards(uint256 amount, uint256 duration) external onlyOwner nonReentrant update(address(0)) {
        require(duration > 0, "duration");
        uint256 before = token.balanceOf(address(this));
        require(token.transferFrom(msg.sender, address(this), amount), "transfer");
        uint256 got = token.balanceOf(address(this)) - before;
        uint256 left = block.timestamp < periodFinish ? (periodFinish - block.timestamp) * rewardRate : 0;
        rewardRate = (got + left) / duration;
        require(rewardRate > 0, "reward too small");
        rewardReserved = rewardReserved - left + rewardRate * duration;
        lastUpdate = block.timestamp;
        periodFinish = block.timestamp + duration;
        emit RewardAdded(got, duration);
    }

    /// Tokens not staked and not owed as rewards (rounding dust, forfeited rewards, wrong transfers).
    function unallocated() public view returns (uint256) {
        uint256 bal = token.balanceOf(address(this));
        uint256 used = totalStaked + rewardReserved;
        return bal > used ? bal - used : 0;
    }

    function recoverUnallocated(address to) external onlyOwner nonReentrant {
        uint256 v = unallocated();
        require(v > 0 && to != address(0), "nothing");
        require(token.transfer(to, v), "transfer");
        emit Recovered(to, v);
    }
}

/// Vesting add-on: lock tokens for a beneficiary with cliff + linear release.
contract EnryVesting {
    struct Lock {
        address beneficiary;
        uint256 amount;
        uint256 released;
        uint64 start;
        uint64 cliff;
        uint64 duration;
    }

    IERC20Min public immutable token;
    Lock[] public locks;

    event LockCreated(uint256 indexed id, address indexed beneficiary, uint256 amount, uint64 start, uint64 cliff, uint64 duration);
    event Released(uint256 indexed id, uint256 amount);
    event Revoked(uint256 indexed id, address indexed to, uint256 unvested);

    mapping(uint256 => address) public revoker;

    constructor(address t) {
        token = IERC20Min(t);
    }

    function lockCount() external view returns (uint256) {
        return locks.length;
    }

    function createLock(address beneficiary, uint256 amount, uint64 cliffSecs, uint64 durationSecs) public returns (uint256 id) {
        require(beneficiary != address(0) && durationSecs > 0 && cliffSecs <= durationSecs, "params");
        uint256 before = token.balanceOf(address(this));
        require(token.transferFrom(msg.sender, address(this), amount), "transfer");
        uint256 got = token.balanceOf(address(this)) - before;
        locks.push(Lock(beneficiary, got, 0, uint64(block.timestamp), cliffSecs, durationSecs));
        id = locks.length - 1;
        emit LockCreated(id, beneficiary, got, uint64(block.timestamp), cliffSecs, durationSecs);
    }

    /// Team-style lock: the creator can stop it; what is already vested stays with the beneficiary.
    function createRevocableLock(address beneficiary, uint256 amount, uint64 cliffSecs, uint64 durationSecs) external returns (uint256 id) {
        id = createLock(beneficiary, amount, cliffSecs, durationSecs);
        revoker[id] = msg.sender;
    }

    function vestedOf(uint256 id) public view returns (uint256) {
        Lock memory l = locks[id];
        if (block.timestamp < l.start + l.cliff) return 0;
        uint256 elapsed = block.timestamp - l.start;
        return elapsed >= l.duration ? l.amount : (l.amount * elapsed) / l.duration;
    }

    function releasable(uint256 id) public view returns (uint256) {
        return vestedOf(id) - locks[id].released;
    }

    function revoke(uint256 id) external {
        require(revoker[id] == msg.sender && msg.sender != address(0), "not revocable");
        Lock storage l = locks[id];
        uint256 v = vestedOf(id);
        uint256 back = l.amount - v;
        l.amount = v;
        l.duration = uint64(block.timestamp - l.start);
        if (l.duration == 0) l.duration = 1;
        l.cliff = 0;
        revoker[id] = address(0);
        if (back > 0) require(token.transfer(msg.sender, back), "transfer");
        emit Revoked(id, msg.sender, back);
    }

    function release(uint256 id) external {
        uint256 r = releasable(id);
        require(r > 0, "nothing");
        locks[id].released += r;
        require(token.transfer(locks[id].beneficiary, r), "transfer");
        emit Released(id, r);
    }
}

library SafeTok {
    function _call(address token, bytes memory data) private {
        (bool ok, bytes memory ret) = token.call(data);
        require(ok && (ret.length == 0 || abi.decode(ret, (bool))), "token call");
    }

    function safeTransfer(address token, address to, uint256 v) internal {
        if (v > 0) _call(token, abi.encodeWithSelector(0xa9059cbb, to, v));
    }

    function safeTransferFrom(address token, address from, address to, uint256 v) internal {
        if (v > 0) _call(token, abi.encodeWithSelector(0x23b872dd, from, to, v));
    }

    function forceApprove(address token, address spender, uint256 v) internal {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0x095ea7b3, spender, v));
        if (!ok || (ret.length > 0 && !abi.decode(ret, (bool)))) {
            _call(token, abi.encodeWithSelector(0x095ea7b3, spender, 0));
            _call(token, abi.encodeWithSelector(0x095ea7b3, spender, v));
        }
    }
}

/// Swap & bridge gateway: takes the platform swap fee (registry, default 1%, max 3%, 0 for privileged wallets)
/// and routes the rest through a V2 DEX router or an allow-listed aggregator/bridge (e.g. LI.FI).
contract EnrySwap is EnryOwned {
    using SafeTok for address;
    IEnryFeeRegistry public immutable registry;
    address public router;
    mapping(address => bool) public aggregators;
    bool private locked;

    event Swapped(address indexed user, address indexed tokenIn, address indexed tokenOut, uint256 amountIn, uint256 fee);
    event Bridged(address indexed user, address indexed token, address indexed target, uint256 amountIn, uint256 fee);
    event RouterUpdated(address router);
    event AggregatorUpdated(address indexed target, bool allowed);

    modifier nonReentrant() {
        require(!locked, "reentrant");
        locked = true;
        _;
        locked = false;
    }

    /// The initial router and aggregator (optional, 0 = none) are set at deploy; later changes wait 48h.
    constructor(address reg, address r, address agg) {
        registry = IEnryFeeRegistry(reg);
        owner = msg.sender;
        router = r;
        emit OwnershipTransferred(address(0), msg.sender);
        emit RouterUpdated(r);
        if (agg != address(0)) {
            require(agg.code.length > 0, "not a contract");
            aggregators[agg] = true;
            emit AggregatorUpdated(agg, true);
        }
    }

    function feeBps(address user) public view returns (uint256) {
        return EnryFees.swap(registry, user);
    }

    function setRouter(address r) external onlyOwner {
        if (!_delayed()) return;
        router = r;
        emit RouterUpdated(r);
    }

    function setAggregator(address target, bool allowed) external onlyOwner {
        require(target.code.length > 0, "not a contract");
        if (allowed && !_delayed()) return;
        aggregators[target] = allowed;
        emit AggregatorUpdated(target, allowed);
    }

    function _sendEth(address to, uint256 v) private {
        if (v == 0) return;
        (bool ok, ) = payable(to).call{value: v}("");
        require(ok, "eth send");
    }

    function swapExactETHForTokens(uint256 minOut, address[] calldata path, uint256 deadline) external payable nonReentrant {
        require(msg.value > 0, "amount");
        uint256 fee = (msg.value * feeBps(msg.sender)) / 10000;
        _sendEth(registry.feeRecipient(), fee);
        IV2Router(router).swapExactETHForTokensSupportingFeeOnTransferTokens{value: msg.value - fee}(minOut, path, msg.sender, deadline);
        emit Swapped(msg.sender, address(0), path[path.length - 1], msg.value, fee);
    }

    function _pull(address token, uint256 amount, address spender) internal returns (uint256 net) {
        uint256 before = IERC20Min(token).balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        uint256 got = IERC20Min(token).balanceOf(address(this)) - before;
        uint256 fee = (got * feeBps(msg.sender)) / 10000;
        token.safeTransfer(registry.feeRecipient(), fee);
        net = IERC20Min(token).balanceOf(address(this));
        token.forceApprove(spender, net);
        emit Swapped(msg.sender, token, address(0), amount, fee);
    }

    function swapExactTokensForETH(uint256 amountIn, uint256 minOut, address[] calldata path, uint256 deadline) external nonReentrant {
        uint256 net = _pull(path[0], amountIn, router);
        IV2Router(router).swapExactTokensForETHSupportingFeeOnTransferTokens(net, minOut, path, msg.sender, deadline);
    }

    function swapExactTokensForTokens(uint256 amountIn, uint256 minOut, address[] calldata path, uint256 deadline) external nonReentrant {
        uint256 net = _pull(path[0], amountIn, router);
        IV2Router(router).swapExactTokensForTokensSupportingFeeOnTransferTokens(net, minOut, path, msg.sender, deadline);
    }

    /// Native coin -> any chain/token via an allow-listed aggregator. expectedNet must equal the quoted amount.
    function bridgeNative(address target, uint256 expectedNet, bytes calldata data) external payable nonReentrant {
        require(aggregators[target], "target");
        uint256 fee = (msg.value * feeBps(msg.sender)) / 10000;
        uint256 net = msg.value - fee;
        require(net == expectedNet, "quote amount");
        _sendEth(registry.feeRecipient(), fee);
        (bool ok, bytes memory ret) = target.call{value: net}(data);
        if (!ok) assembly { revert(add(ret, 32), mload(ret)) }
        emit Bridged(msg.sender, address(0), target, msg.value, fee);
    }

    /// ERC20 -> any chain/token via an allow-listed aggregator. The quote must be made for gross - fee.
    function bridgeToken(address token, uint256 gross, address target, address spender, bytes calldata data) external payable nonReentrant {
        require(aggregators[target], "target");
        uint256 fee = (gross * feeBps(msg.sender)) / 10000;
        token.safeTransferFrom(msg.sender, address(this), gross);
        token.safeTransfer(registry.feeRecipient(), fee);
        token.forceApprove(spender, gross - fee);
        (bool ok, bytes memory ret) = target.call{value: msg.value}(data);
        if (!ok) assembly { revert(add(ret, 32), mload(ret)) }
        token.forceApprove(spender, 0);
        uint256 left = IERC20Min(token).balanceOf(address(this));
        if (left > 0) token.safeTransfer(msg.sender, left);
        emit Bridged(msg.sender, token, target, gross, fee);
    }
}

interface IERC721Receiver {
    function onERC721Received(address operator, address from, uint256 tokenId, bytes calldata data) external returns (bytes4);
}

/// Enrycoin mascot NFT collection (EnryStyle outfits): fixed designs with price & max supply, real mint to the wallet,
/// built-in marketplace taking the platform fee (1%-3%) on every resale, EIP-2981 royalty 3% for external markets.
contract EnryMascotNFT is EnryOwned {
    struct Design {
        uint256 price;
        uint32 maxSupply;
        uint32 minted;
        bool active;
    }

    string public constant name = "Enrycoin Mascot EnryStyle";
    string public constant symbol = "ITALNFT";
    uint256 public constant ROYALTY_BPS = 300;
    IEnryFeeRegistry public immutable registry;
    string public baseURI;
    bool public metadataFrozen;
    uint256 public totalSupply;
    mapping(uint256 => Design) public designs;
    mapping(uint256 => uint256) public designOf;
    mapping(uint256 => uint256) public listings;
    mapping(uint256 => address) private owners;
    mapping(address => uint256) public balanceOf;
    mapping(uint256 => address) public getApproved;
    mapping(address => mapping(address => bool)) public isApprovedForAll;
    bool private locked;

    event Transfer(address indexed from, address indexed to, uint256 indexed tokenId);
    event Approval(address indexed owner, address indexed approved, uint256 indexed tokenId);
    event ApprovalForAll(address indexed owner, address indexed operator, bool approved);
    event DesignSet(uint256 indexed designId, uint256 price, uint32 maxSupply, bool active);
    event Minted(address indexed to, uint256 indexed tokenId, uint256 indexed designId, uint256 price);
    event Listed(uint256 indexed tokenId, address indexed seller, uint256 price);
    event Sold(uint256 indexed tokenId, address indexed seller, address indexed buyer, uint256 price, uint256 fee);
    event MetadataFrozen(string baseURI);

    modifier nonReentrant() {
        require(!locked, "reentrant");
        locked = true;
        _;
        locked = false;
    }

    constructor(address reg, string memory uri) {
        registry = IEnryFeeRegistry(reg);
        owner = msg.sender;
        baseURI = uri;
        emit OwnershipTransferred(address(0), msg.sender);
    }

    function setDesign(uint256 id, uint256 price, uint32 maxSupply, bool active) external onlyOwner {
        require(maxSupply >= designs[id].minted, "supply");
        Design storage d = designs[id];
        d.price = price;
        d.maxSupply = maxSupply;
        d.active = active;
        emit DesignSet(id, price, maxSupply, active);
    }

    function setDesigns(uint256[] calldata ids, uint256[] calldata prices, uint32[] calldata supplies, bool[] calldata actives) external onlyOwner {
        require(ids.length == prices.length && ids.length == supplies.length && ids.length == actives.length, "length");
        for (uint256 i = 0; i < ids.length; i++) {
            Design storage d = designs[ids[i]];
            require(supplies[i] >= d.minted, "supply");
            d.price = prices[i];
            d.maxSupply = supplies[i];
            d.active = actives[i];
            emit DesignSet(ids[i], prices[i], supplies[i], actives[i]);
        }
    }

    function setBaseURI(string calldata uri) external onlyOwner {
        require(!metadataFrozen, "metadata frozen");
        baseURI = uri;
    }

    /// Makes the metadata address permanent: nobody can change it anymore.
    function freezeMetadata() external onlyOwner {
        metadataFrozen = true;
        emit MetadataFrozen(baseURI);
    }

    function ownerOf(uint256 id) public view returns (address o) {
        o = owners[id];
        require(o != address(0), "no token");
    }

    function tokenURI(uint256 id) external view returns (string memory) {
        ownerOf(id);
        return string(abi.encodePacked(baseURI, _str(designOf[id])));
    }

    function supportsInterface(bytes4 i) external pure returns (bool) {
        return i == 0x01ffc9a7 || i == 0x80ac58cd || i == 0x5b5e139f || i == 0x2a55205a;
    }

    function royaltyInfo(uint256, uint256 salePrice) external view returns (address, uint256) {
        return (registry.feeRecipient(), (salePrice * ROYALTY_BPS) / 10000);
    }

    function mint(uint256 designId) external payable nonReentrant returns (uint256 id) {
        Design storage d = designs[designId];
        require(d.active, "design off");
        require(d.minted < d.maxSupply, "sold out");
        require(msg.value == d.price, "price");
        d.minted += 1;
        id = ++totalSupply;
        designOf[id] = designId;
        owners[id] = msg.sender;
        balanceOf[msg.sender] += 1;
        emit Transfer(address(0), msg.sender, id);
        emit Minted(msg.sender, id, designId, msg.value);
        _sendEth(registry.feeRecipient(), msg.value);
    }

    function list(uint256 id, uint256 price) external {
        require(ownerOf(id) == msg.sender, "not owner");
        listings[id] = price;
        emit Listed(id, msg.sender, price);
    }

    function buy(uint256 id) external payable nonReentrant {
        uint256 price = listings[id];
        require(price > 0 && msg.value == price, "price");
        address seller = ownerOf(id);
        uint256 fee = (price * EnryFees.platform(registry, seller, msg.sender)) / 10000;
        _move(seller, msg.sender, id);
        emit Sold(id, seller, msg.sender, price, fee);
        _sendEth(registry.feeRecipient(), fee);
        _sendEth(seller, price - fee);
    }

    function approve(address to, uint256 id) external {
        address o = ownerOf(id);
        require(msg.sender == o || isApprovedForAll[o][msg.sender], "not allowed");
        getApproved[id] = to;
        emit Approval(o, to, id);
    }

    function setApprovalForAll(address op, bool v) external {
        isApprovedForAll[msg.sender][op] = v;
        emit ApprovalForAll(msg.sender, op, v);
    }

    function transferFrom(address from, address to, uint256 id) public {
        require(ownerOf(id) == from, "from");
        require(msg.sender == from || getApproved[id] == msg.sender || isApprovedForAll[from][msg.sender], "not allowed");
        _move(from, to, id);
    }

    function safeTransferFrom(address from, address to, uint256 id) external {
        safeTransferFrom(from, to, id, "");
    }

    function safeTransferFrom(address from, address to, uint256 id, bytes memory data) public {
        transferFrom(from, to, id);
        if (to.code.length > 0) {
            require(IERC721Receiver(to).onERC721Received(msg.sender, from, id, data) == IERC721Receiver.onERC721Received.selector, "receiver");
        }
    }

    function _move(address from, address to, uint256 id) private {
        require(to != address(0), "zero");
        delete getApproved[id];
        if (listings[id] != 0) {
            delete listings[id];
            emit Listed(id, from, 0);
        }
        balanceOf[from] -= 1;
        balanceOf[to] += 1;
        owners[id] = to;
        emit Transfer(from, to, id);
    }

    function _sendEth(address to, uint256 v) private {
        if (v == 0) return;
        (bool ok, ) = payable(to).call{value: v}("");
        require(ok, "eth send");
    }

    function _str(uint256 v) private pure returns (string memory) {
        if (v == 0) return "0";
        uint256 j = v;
        uint256 len;
        while (j != 0) { len++; j /= 10; }
        bytes memory b = new bytes(len);
        while (v != 0) { len--; b[len] = bytes1(uint8(48 + (v % 10))); v /= 10; }
        return string(b);
    }
}

/// Enrycoin Notary: registers a document fingerprint (SHA-256) with sender and block time. The file never leaves the user's device.
/// Small native fee, discounted for ENRY holders (registry v2.1+). Fees are collected here and sent to the registry wallet
/// with withdrawFees(), so a wallet that rejects payments can never block a certification.
contract EnryNotary is EnryOwned {
    struct Cert { address by; uint64 at; }

    IEnryFeeRegistry public immutable registry;
    uint256 public feeWei;
    uint256 public accruedFees;
    uint256 public constant MAX_FEE = 0.05 ether;
    mapping(bytes32 => Cert) public certs;

    event Certified(bytes32 indexed hash, address indexed by, uint256 at, string label);
    event FeeUpdated(uint256 feeWei);
    event FeesWithdrawn(address indexed to, uint256 amount);

    constructor(address reg, uint256 fee) {
        require(reg != address(0) && fee <= MAX_FEE, "params");
        registry = IEnryFeeRegistry(reg);
        owner = msg.sender;
        feeWei = fee;
        emit OwnershipTransferred(address(0), msg.sender);
    }

    function priceFor(address a) public view returns (uint256) {
        if (registry.isFeeExempt(a)) return 0;
        (bool ok, bytes memory d) = address(registry).staticcall(abi.encodeWithSignature("discountBps(address)", a));
        uint256 disc = ok && d.length == 32 ? abi.decode(d, (uint256)) : 0;
        if (disc > 5000) disc = 5000;
        return (feeWei * (10000 - disc)) / 10000;
    }

    function certify(bytes32 hash, string calldata label) external payable {
        require(hash != bytes32(0), "hash");
        require(certs[hash].at == 0, "gia certificato");
        require(bytes(label).length <= 120, "label");
        uint256 p = priceFor(msg.sender);
        require(msg.value >= p, "fee");
        certs[hash] = Cert(msg.sender, uint64(block.timestamp));
        accruedFees += p;
        emit Certified(hash, msg.sender, block.timestamp, label);
        if (msg.value > p) { (bool s2, ) = msg.sender.call{value: msg.value - p}(""); require(s2, "refund"); }
    }

    /// Anyone can trigger it: the money always goes to the official registry fee wallet.
    function withdrawFees() external {
        uint256 v = accruedFees;
        require(v > 0, "nothing");
        accruedFees = 0;
        address to = registry.feeRecipient();
        (bool ok, ) = to.call{value: v}("");
        require(ok, "pay");
        emit FeesWithdrawn(to, v);
    }

    function setFee(uint256 fee) external onlyOwner {
        require(fee <= MAX_FEE, "owner/fee");
        feeWei = fee;
        emit FeeUpdated(fee);
    }
}

/// ENRY on bridge networks (Base, Optimism, BNB…): starts at 0. Only Chainlink CCIP pools mint (arrivals) and burn
/// (departures), so ENRY on all networks together never exceeds the supply locked on Ethereum. No fees, no taxes.
contract EnryRemote is EnryOwned {
    string public constant name = "Enrycoin";
    string public constant symbol = "ENRY";
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    uint256 public minterCount;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => bool) public isMinter;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event MinterSet(address indexed minter, bool enabled);

    constructor(address o) {
        owner = o == address(0) ? msg.sender : o;
        emit OwnershipTransferred(address(0), owner);
    }

    function getCCIPAdmin() external view returns (address) {
        return owner;
    }

    // The first pool is set at once (nothing minted yet); any later minter waits 48h. Revoking is immediate.
    function setMinter(address m, bool v) external onlyOwner {
        require(m != address(0) && isMinter[m] != v, "minter");
        if (v && (minterCount != 0 || totalSupply != 0) && !_delayed()) return;
        isMinter[m] = v;
        if (v) minterCount++;
        else minterCount--;
        emit MinterSet(m, v);
    }

    function mint(address to, uint256 amount) external {
        require(isMinter[msg.sender], "not minter");
        require(to != address(0), "zero");
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function burn(uint256 amount) external {
        _burn(msg.sender, amount);
    }

    function burn(address from, uint256 amount) external {
        _spend(from, amount);
        _burn(from, amount);
    }

    function burnFrom(address from, uint256 amount) external {
        _spend(from, amount);
        _burn(from, amount);
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        _spend(from, amount);
        _transfer(from, to, amount);
        return true;
    }

    function _spend(address from, uint256 amount) internal {
        if (from == msg.sender) return;
        uint256 a = allowance[from][msg.sender];
        if (a != type(uint256).max) {
            require(a >= amount, "allowance");
            allowance[from][msg.sender] = a - amount;
        }
    }

    function _transfer(address from, address to, uint256 amount) internal {
        require(to != address(0), "zero");
        require(balanceOf[from] >= amount, "balance");
        unchecked {
            balanceOf[from] -= amount;
        }
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }

    function _burn(address from, uint256 amount) internal {
        require(balanceOf[from] >= amount, "balance");
        unchecked {
            balanceOf[from] -= amount;
            totalSupply -= amount;
        }
        emit Transfer(from, address(0), amount);
    }
}
