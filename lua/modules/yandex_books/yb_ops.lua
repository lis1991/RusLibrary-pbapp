--[[
yb_ops.lua — ТОЧНЫЕ тексты GraphQL-операций Яндекс Книг, захваченные из
реального клиента books.yandex.ru (headless-браузер, сверка с HAR).

ВАЖНО: сервер /node-api/p-graphql/ держит белый список операций и сверяет
ТЕКСТ запроса байт-в-байт ("Whitelist: query not found"). Эти строки менять
нельзя: ни пробелы, ни порядок полей. RootPreload уходит на другой эндпоинт
(/node-api/bff-graphql-api/, директива @bff), где текст сверяется мягче,
но формат оставлен как в реестре SSR-страниц.

Источники захвата (2026-12-15):
  - Search, SearchTabs: POST при отправке формы поиска (browser session);
  - RootPreload: реестр preload-запросов в SSR HTML (страница «Мои авторы»),
    проверен живым POST на bff-graphql-api (200, userMeta.authenticated=true).
]]

local OPS = {}

OPS.Search = [==[query Search($search: String!, $cursor: String!, $type: Type, $noMisspell: Boolean) {
  search(
    query: {cursor: $cursor, query: $search, type: $type, noMisspell: $noMisspell}
  ) {
    cursor
    misspell {
      ...FSearchMisspellItem
      __typename
    }
    page {
      ...FSearchItem
      __typename
    }
    __typename
  }
}

fragment FSearchCover on Cover {
  url
  ratio
  backgroundColorHex
  __typename
}

fragment FSearchUser on User {
  name
  uuid
  login
  followersCount
  avatar {
    ...FSearchCover
    __typename
  }
  __typename
}

fragment FSearchTopic on Topic {
  name
  uuid
  totalBook
  slug
  parent {
    slug
    name
    __typename
  }
  __typename
}

fragment FSearchBookPerson on Person {
  uuid
  name
  hidden
  __typename
}

fragment FSearchSeries on Series {
  uuid
  name
  cover {
    ...FSearchCover
    __typename
  }
  items {
    total
    followersCount
    __typename
  }
  authors {
    ...FSearchBookPerson
    __typename
  }
  __typename
}

fragment FSearchPerson on Person {
  name
  uuid
  roles
  worksCount
  author {
    totalBook
    __typename
  }
  narrator {
    totalBook
    __typename
  }
  translator {
    totalBook
    __typename
  }
  avatar {
    ...FSearchCover
    __typename
  }
  __typename
}

fragment FBookSearch on Book {
  initUuid
  name
  cover {
    ...FSearchCover
    __typename
  }
  authors {
    ...FSearchBookPerson
    __typename
  }
  purchaseOffer {
    price
    currency
    __typename
  }
  __typename
}

fragment FBookSearchItem on Book {
  ...FBookSearch
  tags {
    name
    value
    __typename
  }
  __typename
}

fragment FSearchBookProgress on Progress {
  inLibrary
  finished
  progress
  __typename
}

fragment FSearchAvailability on Availability {
  ageRestriction {
    name
    value
    __typename
  }
  __typename
}

fragment FSearchTextBook on TextBook {
  book {
    ...FBookSearchItem
    auditory {
      total
      __typename
    }
    __typename
  }
  progress {
    ...FSearchBookProgress
    __typename
  }
  availability {
    ...FSearchAvailability
    __typename
  }
  __typename
}

fragment FSearchAudioBook on AudioBook {
  book {
    ...FBookSearchItem
    auditory {
      total
      __typename
    }
    __typename
  }
  narrators {
    ...FSearchBookPerson
    __typename
  }
  progress {
    ...FSearchBookProgress
    __typename
  }
  availability {
    ...FSearchAvailability
    __typename
  }
  __typename
}

fragment FSearchComicBook on ComicBook {
  book {
    ...FBookSearchItem
    auditory {
      total
      __typename
    }
    __typename
  }
  progress {
    ...FSearchBookProgress
    __typename
  }
  availability {
    ...FSearchAvailability
    __typename
  }
  __typename
}

fragment FSearchBookshelf on Bookshelf {
  uuid
  name
  followersCount
  cover {
    ...FSearchCover
    __typename
  }
  description
  postsCount
  user {
    uuid
    avatar {
      ...FSearchCover
      __typename
    }
    name
    __typename
  }
  availability {
    ageRestriction {
      value
      __typename
    }
    __typename
  }
  __typename
}

fragment FSearchPublisher on Publisher {
  name
  uuid
  worksCount
  avatar {
    ...FSearchCover
    __typename
  }
  __typename
}

fragment FSearchTextSerial on TextSerial {
  book {
    ...FBookSearchItem
    auditory {
      total
      __typename
    }
    __typename
  }
  episodes {
    total
    __typename
  }
  progress {
    ...FSearchBookProgress
    __typename
  }
  availability {
    ageRestriction {
      name
      value
      __typename
    }
    __typename
  }
  __typename
}

fragment FSearchMisspellItem on MisspellItem {
  correctedText
  correctionType
  __typename
}

fragment FSearchItem on SearchItem {
  ...FSearchUser
  ...FSearchTopic
  ...FSearchSeries
  ...FSearchPerson
  ...FSearchTextBook
  ...FSearchAudioBook
  ...FSearchComicBook
  ...FSearchBookshelf
  ...FSearchPublisher
  ...FSearchTextSerial
  __typename
}]==]

OPS.SearchTabs = [==[query SearchTabs($search: String!, $noMisspell: Boolean) {
  searchTabs: search(query: {cursor: "", query: $search, noMisspell: $noMisspell}) {
    rankedFilter {
      filterType
      __typename
    }
    __typename
  }
}]==]

-- Операции, отправляемые на /node-api/bff-graphql-api/ (директива @bff)
OPS.RootPreload = [==[query RootPreload@bff{userMeta{puid isStaff authenticated country subscriptionRegionId connectionId sessionStatus isInternalNet}userProfile{id name login yuid email avatar{large small}}notificationsStatus{has_unread_notifications}}]==]

-- Библиотека пользователя («Мои книги», прокрутка): захвачено HAR v2
-- (2026-12-15, страница /@me/books/all). Эндпоинт /graphql-proxy,
-- нужен заголовок x-csrf-token (берётся из HTML любой страницы сайта,
-- поле "csrfToken" в flight-полезной нагрузке; см. YandexBooksClient).
OPS.GetUserLibrary = [==[
    query GetUserLibrary($userLogin: String!, $params: UserLibraryBooksParamsInput!) {
  user(login: $userLogin) {
    library {
      books(params: $params) {
        cursor
        page {
          __typename
          ... on AudioBook {
            availability {
              ...FAvailability
            }
            progress {
              ...FProgress
            }
            book {
              ...FBook
            }
            listenersCount
          }
          ... on TextBook {
            availability {
              ...FAvailability
            }
            progress {
              ...FProgress
            }
            book {
              ...FBook
            }
            readersCount
          }
          ... on TextSerial {
            episodes {
              total
            }
            availability {
              ...FAvailability
            }
            progress {
              ...FProgress
            }
            book {
              ...FBook
            }
            readersCount
          }
          ... on ComicBook {
            availability {
              ...FAvailability
            }
            progress {
              ...FProgress
            }
            book {
              ...FBook
            }
            readersCount
          }
        }
      }
    }
  }
}
    
    fragment FAvailability on Availability {
  __typename
  ageRestriction {
    __typename
    name
    value
  }
  state {
    ... on Unavailable {
      __typename
      reason
    }
    ... on Available {
      __typename
      full
    }
  }
}
    

    fragment FProgress on Progress {
  inLibrary
  finished
  progress
  __typename
}
    

    fragment FBook on Book {
  uuid
  initUuid
  name
  annotation
  ageRestriction
  editorAnnotation
  cover {
    ...FCover
  }
  topics {
    name
    totalBook
    uuid
  }
  publisher {
    uuid
    name
    avatar {
      ...FCover
    }
  }
  translators {
    uuid
    name
    narrator {
      totalBook
    }
    author {
      totalBook
    }
    author {
      totalBook
    }
    translator {
      totalBook
    }
    avatar {
      ...FCover
    }
  }
  authors {
    ...FPerson
  }
}
    

    fragment FCover on Cover {
  url
  ratio
  backgroundColorHex
  fromShedevrum
  __typename
}
    

    fragment FPerson on Person {
  uuid
  hidden
  avatar {
    ...FCover
    __typename
  }
  author {
    totalBook
    __typename
  }
  name
  roles
  narrator {
    totalBook
    __typename
  }
  translator {
    totalBook
    __typename
  }
  __typename
}
    ]==]

return OPS
