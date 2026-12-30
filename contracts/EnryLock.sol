// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IERC20Lock {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
}

/// @title Enrycoin liquidity lock
/// @notice Public, immutable locker for DEX pool shares (LP tokens). No owner, no fees, no way to unlock early:
/// each lock can only be extended by its owner and withdrawn by its owner after the unlock date.
contract EnryLiquidityLock {
    struct Lock {
        address token;
        address owner;
        uint256 amount;
        uint64 lockedAt;
        uint64 unlockAt;
        bool withdrawn;
    }

    uint256 public constant MAX_LOCK = 3650 days;
    Lock[] private _locks;
    mapping(address => uint256[]) private _byToken;
    bool private _entered;

    event Locked(uint256 indexed id, address indexed token, address indexed owner, uint256 amount, uint64 unlockAt);
    event Extended(uint256 indexed id, uint64 unlockAt);
    event Withdrawn(uint256 indexed id, address indexed to, uint256 amount);

    modifier nonReentrant() {
        require(!_entered, "reentrant");
        _entered = true;
        _;
        _entered = false;
    }

    function lock(address token, uint256 amount, uint64 unlockAt) external nonReentrant returns (uint256 id) {
        require(token != address(0) && amount > 0, "amount");
        require(unlockAt > block.timestamp + 1 days && unlockAt <= block.timestamp + MAX_LOCK, "unlock date");
        uint256 before = IERC20Lock(token).balanceOf(address(this));
        require(IERC20Lock(token).transferFrom(msg.sender, address(this), amount), "transfer");
        uint256 got = IERC20Lock(token).balanceOf(address(this)) - before;
        require(got > 0, "nothing received");
        id = _locks.length;
        _locks.push(Lock(token, msg.sender, got, uint64(block.timestamp), unlockAt, false));
        _byToken[token].push(id);
        emit Locked(id, token, msg.sender, got, unlockAt);
    }

    function extend(uint256 id, uint64 unlockAt) external {
        Lock storage l = _locks[id];
        require(msg.sender == l.owner && !l.withdrawn, "not owner");
        require(unlockAt > l.unlockAt && unlockAt <= block.timestamp + MAX_LOCK, "unlock date");
        l.unlockAt = unlockAt;
        emit Extended(id, unlockAt);
    }

    function withdraw(uint256 id) external nonReentrant {
        Lock storage l = _locks[id];
        require(msg.sender == l.owner, "not owner");
        require(!l.withdrawn, "withdrawn");
        require(block.timestamp >= l.unlockAt, "still locked");
        l.withdrawn = true;
        require(IERC20Lock(l.token).transfer(l.owner, l.amount), "transfer");
        emit Withdrawn(id, l.owner, l.amount);
    }

    function lockCount() external view returns (uint256) {
        return _locks.length;
    }

    function getLock(uint256 id) external view returns (Lock memory) {
        return _locks[id];
    }

    function locksOf(address token) external view returns (Lock[] memory out, uint256[] memory ids) {
        ids = _byToken[token];
        out = new Lock[](ids.length);
        for (uint256 i = 0; i < ids.length; i++) out[i] = _locks[ids[i]];
    }
}
