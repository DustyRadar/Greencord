use thiserror::Error;

#[derive(Debug, Error)]
pub enum MtpError {
    #[error("No compatible Android MTP device found")]
    DeviceNotFound,

    #[error("USB interface is busy or claimed by another app (such as ptpcamerad, Image Capture, or Android File Transfer)")]
    InterfaceBusy,

    #[error("USB permission denied: {0}")]
    PermissionDenied(String),

    #[error("Device disconnected")]
    Disconnected,

    #[error("USB transfer timed out")]
    Timeout,

    #[error("USB endpoint stalled")]
    Stalled,

    #[error("Transfer cancelled")]
    Cancelled,

    #[error("USB error: {0}")]
    Usb(String),

    #[error("MTP protocol error: {0}")]
    Protocol(String),

    #[error("MTP device returned error code 0x{code:04X} ({name})")]
    DeviceResponse { code: u16, name: &'static str },

    #[error("Operation not supported by this device: {0}")]
    Unsupported(&'static str),

    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
}

pub type MtpResult<T> = Result<T, MtpError>;

pub fn response_code_name(code: u16) -> &'static str {
    match code {
        0x2001 => "OK",
        0x2002 => "GeneralError",
        0x2003 => "SessionNotOpen",
        0x2004 => "InvalidTransactionID",
        0x2005 => "OperationNotSupported",
        0x2006 => "ParameterNotSupported",
        0x2007 => "IncompleteTransfer",
        0x2008 => "InvalidStorageID",
        0x2009 => "InvalidObjectHandle",
        0x200A => "DevicePropNotSupported",
        0x200B => "InvalidObjectFormatCode",
        0x200C => "StoreFull",
        0x200D => "ObjectWriteProtected",
        0x200E => "StoreReadOnly",
        0x200F => "AccessDenied",
        0x2010 => "NoThumbnailPresent",
        0x2011 => "SelfTestFailed",
        0x2012 => "PartialDeletion",
        0x2013 => "StoreNotAvailable",
        0x2014 => "SpecificationByFormatUnsupported",
        0x2015 => "NoValidObjectInfo",
        0x2016 => "InvalidCodeFormat",
        0x2017 => "UnknownVendorCode",
        0x2018 => "CaptureAlreadyTerminated",
        0x2019 => "DeviceBusy",
        0x201A => "InvalidParentObject",
        0x201B => "InvalidDevicePropFormat",
        0x201C => "InvalidDevicePropValue",
        0x201D => "InvalidParameter",
        0x201E => "SessionAlreadyOpen",
        0x201F => "TransactionCancelled",
        0x2020 => "SpecificationOfDestinationUnsupported",
        0xA801 => "InvalidObjectPropCode",
        0xA802 => "InvalidObjectPropFormat",
        0xA803 => "InvalidObjectPropValue",
        0xA804 => "InvalidObjectReference",
        0xA805 => "GroupNotSupported",
        0xA806 => "InvalidDataset",
        0xA807 => "SpecificationByGroupUnsupported",
        0xA808 => "SpecificationByDepthUnsupported",
        0xA809 => "ObjectTooLarge",
        0xA80A => "ObjectPropNotSupported",
        _ => "UnknownResponse",
    }
}
