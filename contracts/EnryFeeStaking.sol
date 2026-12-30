// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IFsToken {
    function balanceOf(address a) external view returns (uint256);
    function transfer(address to, uint256 v) external returns (bool);
    function transferFrom(address f, address to, uint256 v) external returns (bool);
}

interface IFsRouter {
    function WETH() external view returns (address);
    function swapExactETHForTokensSupportingFeeOnTransferTokens(uint256 amountOutMin, address[] calldata path, address to, uint256 deadline) external payable;
}

/// Commission staking: site fees (native coin) arrive here; buyback() spends buybackBps of them to buy ENRY on the DEX
/// and streams the ENRY to stakers over `duration`; the rest goes to the treasury. Rewards are split by shares =
/// amount x tier weight (longer locks weigh more). Weights/locks apply to new deposits; existing shares never change.
contract EnryFeeStaking {
    IFsToken public immutable token;
    address public owner;
    address public pendingOwner;
    address public operator;
    address public treasury;
    address public router;
    uint256 public buybackBps;
    uint256 public duration = 7 days;
    uint256[3] public lockSeconds = [uint256(0), 180 days, 365 days];
    uint256[3] public weightBps = [uint256(10000), 15000, 20000];

    uint256 public rewardRate;
    uint256 public periodFinish;
    uint256 public lastUpdate;
    uint256 public rewardPerShareStored;
    uint256 public totalShares;
    uint256 public totalStaked;
    uint256 public rewardReserved;
    uint256 public queued;
    uint256 public totalBought;
    uint256 public totalEthBuyback;
    uint256 public totalEthTreasury;
    mapping(address => uint256) public sharesOf;
    mapping(address => uint256) public paidPerShare;
    mapping(address => uint256) public rewards;
    mapping(address => mapping(uint256 => uint256)) public stakedIn;
    mapping(address => mapping(uint256 => uint256)) public sharesIn;
    mapping(address => mapping(uint256 => uint256)) public unlockAt;
    bool private locked;

    event Staked(address indexed user, uint256 tier, uint256 amount, uint256 shares);
    event Withdrawn(address indexed user, uint256 tier, uint256 amount);
    event RewardPaid(address indexed user, uint256 amount);
    event Buyback(uint256 ethSpent, uint256 ethTreasury, uint256 enryBought);
    event Funded(address indexed from, uint256 amount);
    event ConfigChanged(string what, uint256 a, uint256 b);
    event AddressChanged(string what, address a);

    modifier onlyOwner() {
        require(msg.sender == owner, "owner");
        _;
    }

    modifier nonReentrant() {
        require(!locked, "reentrant");
        locked = true;
        _;
        locked = false;
    }

    modifier update(address a) {
        if (totalShares == 0 && lastUpdate < periodFinish) {
            periodFinish = block.timestamp + (periodFinish - lastUpdate);
            lastUpdate = block.timestamp;
        } else {
            rewardPerShareStored = rewardPerShare();
            lastUpdate = lastApplicable();
        }
        if (a != address(0)) {
            rewards[a] = earned(a);
            paidPerShare[a] = rewardPerShareStored;
        }
        _;
    }

    constructor(address t, address router_, address treasury_, address operator_, uint256 bps) {
        require(t != address(0) && router_ != address(0) && treasury_ != address(0), "zero");
        require(bps >= 100 && bps <= 10000, "bps");
        token = IFsToken(t);
        router = router_;
        treasury = treasury_;
        operator = operator_;
        buybackBps = bps;
        owner = msg.sender;
    }

    receive() external payable {}

    // ---------- views ----------
    function lastApplicable() public view returns (uint256) {
        return block.timestamp < periodFinish ? block.timestamp : periodFinish;
    }

    function rewardPerShare() public view returns (uint256) {
        if (totalShares == 0) return rewardPerShareStored;
        return rewardPerShareStored + ((lastApplicable() - lastUpdate) * rewardRate * 1e18) / totalShares;
    }

    function earned(address a) public view returns (uint256) {
        return (sharesOf[a] * (rewardPerShare() - paidPerShare[a])) / 1e18 + rewards[a];
    }

    function tiers() external view returns (uint256[3] memory, uint256[3] memory) {
        return (lockSeconds, weightBps);
    }

    function position(address a) external view returns (uint256[3] memory amt, uint256[3] memory shr, uint256[3] memory unlock) {
        for (uint256 i; i < 3; i++) {
            amt[i] = stakedIn[a][i];
            shr[i] = sharesIn[a][i];
            unlock[i] = unlockAt[a][i];
        }
    }

    function unallocated() public view returns (uint256) {
        uint256 bal = token.balanceOf(address(this));
        uint256 used = totalStaked + rewardReserved + queued;
        return bal > used ? bal - used : 0;
    }

    // ---------- stakers ----------
    function stake(uint256 tier, uint256 amount) external nonReentrant update(msg.sender) {
        require(tier < 3 && amount > 0, "input");
        uint256 got = _pull(msg.sender, amount);
        uint256 s = (got * weightBps[tier]) / 10000;
        require(s > 0, "amount");
        stakedIn[msg.sender][tier] += got;
        sharesIn[msg.sender][tier] += s;
        sharesOf[msg.sender] += s;
        totalShares += s;
        totalStaked += got;
        unlockAt[msg.sender][tier] = block.timestamp + lockSeconds[tier];
        emit Staked(msg.sender, tier, got, s);
    }

    function withdraw(uint256 tier, uint256 amount) external nonReentrant update(msg.sender) {
        _withdraw(tier, amount);
    }

    function claim() external nonReentrant update(msg.sender) {
        _claim();
    }

    function exit(uint256 tier) external nonReentrant update(msg.sender) {
        _withdraw(tier, stakedIn[msg.sender][tier]);
        _claim();
    }

    function _withdraw(uint256 tier, uint256 amount) internal {
        uint256 st = stakedIn[msg.sender][tier];
        require(tier < 3 && amount > 0 && amount <= st, "amount");
        require(block.timestamp >= unlockAt[msg.sender][tier], "locked");
        uint256 s = amount == st ? sharesIn[msg.sender][tier] : (sharesIn[msg.sender][tier] * amount) / st;
        stakedIn[msg.sender][tier] = st - amount;
        sharesIn[msg.sender][tier] -= s;
        sharesOf[msg.sender] -= s;
        totalShares -= s;
        totalStaked -= amount;
        require(token.transfer(msg.sender, amount), "transfer");
        emit Withdrawn(msg.sender, tier, amount);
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

    // ---------- rewards ----------
    /// Spends buybackBps of the collected commissions on ENRY (min `minOut`), sends the rest to the treasury.
    function buyback(uint256 minOut) external nonReentrant update(address(0)) {
        require(msg.sender == operator || msg.sender == owner, "operator");
        uint256 bal = address(this).balance;
        require(bal > 0, "no fees");
        uint256 buy = (bal * buybackBps) / 10000;
        uint256 rest = bal - buy;
        uint256 got;
        if (buy > 0) {
            require(minOut > 0, "minOut");
            address[] memory path = new address[](2);
            path[0] = IFsRouter(router).WETH();
            path[1] = address(token);
            uint256 before = token.balanceOf(address(this));
            IFsRouter(router).swapExactETHForTokensSupportingFeeOnTransferTokens{value: buy}(minOut, path, address(this), block.timestamp);
            got = token.balanceOf(address(this)) - before;
            totalBought += got;
            totalEthBuyback += buy;
            _notify(got);
        }
        if (rest > 0) {
            totalEthTreasury += rest;
            (bool ok, ) = payable(treasury).call{value: rest}("");
            require(ok, "treasury");
        }
        emit Buyback(buy, rest, got);
    }

    /// Anyone can add ENRY to the reward stream (e.g. from the Community quota).
    function fund(uint256 amount) external nonReentrant update(address(0)) {
        uint256 got = _pull(msg.sender, amount);
        _notify(got);
        emit Funded(msg.sender, got);
    }

    function _notify(uint256 amount) internal {
        uint256 left = block.timestamp < periodFinish ? (periodFinish - block.timestamp) * rewardRate : 0;
        uint256 total = amount + queued + left;
        uint256 rate = total / duration;
        if (rate == 0) {
            queued += amount;
            return;
        }
        queued = 0;
        rewardRate = rate;
        rewardReserved = rewardReserved - left + rate * duration;
        lastUpdate = block.timestamp;
        periodFinish = block.timestamp + duration;
    }

    function _pull(address from, uint256 amount) internal returns (uint256) {
        uint256 before = token.balanceOf(address(this));
        require(token.transferFrom(from, address(this), amount), "transfer");
        return token.balanceOf(address(this)) - before;
    }

    // ---------- owner ----------
    function setBuybackBps(uint256 bps) external onlyOwner {
        require(bps >= 100 && bps <= 10000, "bps");
        buybackBps = bps;
        emit ConfigChanged("buybackBps", bps, 0);
    }

    function setTier(uint256 tier, uint256 lock, uint256 weight) external onlyOwner {
        require(tier < 3 && lock <= 730 days && weight >= 10000 && weight <= 50000, "tier");
        lockSeconds[tier] = lock;
        weightBps[tier] = weight;
        emit ConfigChanged("tier", lock, weight);
    }

    function setDuration(uint256 d) external onlyOwner {
        require(d >= 1 days && d <= 90 days, "duration");
        duration = d;
        emit ConfigChanged("duration", d, 0);
    }

    function setOperator(address a) external onlyOwner {
        operator = a;
        emit AddressChanged("operator", a);
    }

    function setTreasury(address a) external onlyOwner {
        require(a != address(0), "zero");
        treasury = a;
        emit AddressChanged("treasury", a);
    }

    function setRouter(address a) external onlyOwner {
        require(a != address(0), "zero");
        router = a;
        emit AddressChanged("router", a);
    }

    function recoverUnallocated(address to) external onlyOwner nonReentrant {
        uint256 v = unallocated();
        require(v > 0 && to != address(0), "nothing");
        require(token.transfer(to, v), "transfer");
    }

    function recoverOther(address t, address to, uint256 v) external onlyOwner nonReentrant {
        require(t != address(token) && to != address(0), "token");
        require(IFsToken(t).transfer(to, v), "transfer");
    }

    function transferOwnership(address n) external onlyOwner {
        pendingOwner = n;
    }

    function acceptOwnership() external {
        require(msg.sender == pendingOwner, "pending");
        owner = pendingOwner;
        pendingOwner = address(0);
    }
}
